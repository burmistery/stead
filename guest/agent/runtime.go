package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	containerd "github.com/containerd/containerd/v2/client"
	"github.com/containerd/containerd/v2/pkg/cio"
	"github.com/containerd/errdefs"
)

const steadContainerDir = configGuestContainerDir

// netnsDir — каталог bind-монтирования netns контейнеров; переменная, чтобы
// тесты могли подставить временный каталог вместо /run/netns.
var netnsDir = "/run/netns"

// prepareSwitchBridge готовит мост и правила перед горячей сменой сети
// запущенного контейнера; в тестах подменяется, чтобы не трогать системную сеть.
var prepareSwitchBridge = func(a *Agent, target *NetworkSpec) error {
	if err := a.setupBridgeForLocked(target); err != nil {
		return fmt.Errorf("сеть %s: %w", target.Name, err)
	}
	if target.Name == "bridge" {
		if err := ensureDockerAPIGuardLocked(); err != nil {
			return fmt.Errorf("защита Docker API от контейнеров без группы: %w", err)
		}
	}
	for _, other := range a.networks {
		if other == nil || other.Name == target.Name || other.Driver != "bridge" || other.Bridge == "" {
			continue
		}
		if err := a.ensureDropPairLocked(target, other); err != nil {
			log.Printf("изоляция %s/%s: %v", target.Name, other.Name, err)
		}
	}
	return nil
}

// runCmd запускает системную команду и возвращает её вывод; переменная, а не
// функция, чтобы тесты могли подменять сетевые команды без реального netns.
var runCmd = func(name string, args ...string) (string, error) {
	cmd := exec.Command(name, args...)
	out, err := cmd.CombinedOutput()
	text := strings.TrimSpace(string(out))
	if err != nil {
		return text, fmt.Errorf("%s %s: %w: %s", name, strings.Join(args, " "), err, text)
	}
	return text, nil
}

func iptablesBin() string {
	if path, err := exec.LookPath("iptables"); err == nil {
		return path
	}
	return "/usr/sbin/iptables"
}

// ---------- проброс портов ----------

// proxyTargetHost выбирает адрес контейнера для прокси порта: в bridge-сети
// без группы это адрес моста stead0, в сети группы — адрес контейнера в
// групповой подсети; 127.0.0.1 годится только для host/none или пока IP ещё
// не назначен.
func proxyTargetHost(mc *managedContainer) string {
	if mc == nil {
		return "127.0.0.1"
	}
	switch canonicalNetworkName(mc.NetMode) {
	case "host", "none":
		return "127.0.0.1"
	default:
		if ip := strings.TrimSpace(mc.IP); ip != "" && ip != "127.0.0.1" {
			return ip
		}
		return "127.0.0.1"
	}
}

// proxySet — слушающие порты и активные соединения одного контейнера.
// При остановке контейнера закрываем не только listener, но и принятые
// соединения (в т.ч. keep-alive из Safari): иначе старый контейнер остаётся
// целью уже открытых соединений, а порт не освобождается до их закрытия.
type proxySet struct {
	mu        sync.Mutex
	listeners []net.Listener
	packets   []*net.UDPConn
	conns     map[net.Conn]struct{}
	closed    bool
}

func newProxySet() *proxySet {
	return &proxySet{conns: make(map[net.Conn]struct{})}
}

func (p *proxySet) addListener(listener net.Listener) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return false
	}
	p.listeners = append(p.listeners, listener)
	return true
}

func (p *proxySet) addPacketListener(conn *net.UDPConn) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return false
	}
	p.packets = append(p.packets, conn)
	return true
}

func (p *proxySet) track(conn net.Conn) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return false
	}
	p.conns[conn] = struct{}{}
	return true
}

func (p *proxySet) untrack(conn net.Conn) {
	p.mu.Lock()
	delete(p.conns, conn)
	p.mu.Unlock()
}

func (p *proxySet) close() {
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return
	}
	p.closed = true
	listeners := p.listeners
	p.listeners = nil
	conns := make([]net.Conn, 0, len(p.conns))
	for conn := range p.conns {
		conns = append(conns, conn)
	}
	p.conns = make(map[net.Conn]struct{})
	packets := p.packets
	p.packets = nil
	p.mu.Unlock()
	for _, listener := range listeners {
		_ = listener.Close()
	}
	for _, conn := range packets {
		_ = conn.Close()
	}
	for _, conn := range conns {
		_ = conn.Close()
	}
}

func (p *proxySet) serve(listener net.Listener, target string) {
	for {
		conn, err := listener.Accept()
		if err != nil {
			return
		}
		if !p.track(conn) {
			_ = conn.Close()
			return
		}
		go func(client net.Conn) {
			defer func() {
				p.untrack(client)
				_ = client.Close()
			}()
			upstream, err := net.DialTimeout("tcp", target, 5*time.Second)
			if err != nil {
				return
			}
			if !p.track(upstream) {
				_ = upstream.Close()
				return
			}
			defer func() {
				p.untrack(upstream)
				_ = upstream.Close()
			}()
			done := make(chan struct{}, 2)
			go func() {
				_, _ = io.Copy(upstream, client)
				if tcp, ok := upstream.(*net.TCPConn); ok {
					_ = tcp.CloseWrite()
				}
				done <- struct{}{}
			}()
			go func() {
				_, _ = io.Copy(client, upstream)
				if tcp, ok := client.(*net.TCPConn); ok {
					_ = tcp.CloseWrite()
				}
				done <- struct{}{}
			}()
			<-done
			<-done
		}(conn)
	}
}

// serveUDP пробрасывает UDP-порт контейнера: датаграммы каждого клиента идут
// через его собственный upstream-сокет к контейнеру, ответы возвращаются тому
// же клиенту. Поток без обмена закрывается по таймауту (60 с).
func (p *proxySet) serveUDP(listener *net.UDPConn, target string) {
	type udpFlow struct {
		conn *net.UDPConn
		last int64 // unix nano последнего обмена, атомарно
	}
	var mu sync.Mutex
	flows := map[string]*udpFlow{}
	closeFlow := func(key string, flow *udpFlow) {
		mu.Lock()
		if current, ok := flows[key]; ok && current == flow {
			delete(flows, key)
		}
		mu.Unlock()
		p.untrack(flow.conn)
		_ = flow.conn.Close()
	}
	go func() {
		ticker := time.NewTicker(15 * time.Second)
		defer ticker.Stop()
		for range ticker.C {
			now := time.Now()
			mu.Lock()
			var idle []*udpFlow
			var idleKeys []string
			for key, flow := range flows {
				if now.Sub(time.Unix(0, atomic.LoadInt64(&flow.last))) > 60*time.Second {
					idle = append(idle, flow)
					idleKeys = append(idleKeys, key)
				}
			}
			mu.Unlock()
			for i, flow := range idle {
				closeFlow(idleKeys[i], flow)
			}
		}
	}()
	buf := make([]byte, 65535)
	for {
		n, addr, err := listener.ReadFromUDP(buf)
		if err != nil {
			return
		}
		key := addr.String()
		mu.Lock()
		flow := flows[key]
		if flow == nil {
			if raddr, rerr := net.ResolveUDPAddr("udp4", target); rerr == nil {
				if upstream, derr := net.DialUDP("udp4", nil, raddr); derr == nil {
					if p.track(upstream) {
						flow = &udpFlow{conn: upstream, last: time.Now().UnixNano()}
						flows[key] = flow
						go func(client *net.UDPAddr, fl *udpFlow) {
							reply := make([]byte, 65535)
							for {
								_ = fl.conn.SetReadDeadline(time.Now().Add(60 * time.Second))
								rn, rerr := fl.conn.Read(reply)
								if rerr != nil {
									break
								}
								atomic.StoreInt64(&fl.last, time.Now().UnixNano())
								_, _ = listener.WriteToUDP(reply[:rn], client)
							}
							closeFlow(client.String(), fl)
						}(addr, flow)
					} else {
						_ = upstream.Close()
					}
				}
			}
		}
		mu.Unlock()
		if flow == nil {
			continue
		}
		atomic.StoreInt64(&flow.last, time.Now().UnixNano())
		_, _ = flow.conn.Write(buf[:n])
	}
}

func (a *Agent) startProxies(mc *managedContainer) error {
	a.closeProxies(mc.ID)
	set := newProxySet()
	fail := func(err error) error {
		set.close()
		return err
	}
	for _, port := range mc.Ports {
		if port.PublicPort == nil {
			continue
		}
		hostPort := *port.PublicPort
		privatePort := port.PrivatePort
		if hostPort < 1 || hostPort > 65535 || privatePort < 1 || privatePort > 65535 {
			continue
		}
		if mc.NetMode == "host" && hostPort == privatePort {
			// В сети гостя контейнер сам слушает этот порт; отдельный прокси не нужен.
			continue
		}
		proto := strings.ToLower(port.Type)
		if proto == "" {
			proto = "tcp"
		}
		targetHost := proxyTargetHost(mc)
		target := net.JoinHostPort(targetHost, strconv.Itoa(privatePort))
		switch proto {
		case "udp":
			conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4zero, Port: hostPort})
			if err != nil {
				return fail(fmt.Errorf("порт %d/udp: %w", hostPort, err))
			}
			if !set.addPacketListener(conn) {
				_ = conn.Close()
				return fail(fmt.Errorf("порт %d/udp: прокси остановлен", hostPort))
			}
			go set.serveUDP(conn, target)
		case "tcp":
			listener, err := net.Listen("tcp4", fmt.Sprintf("0.0.0.0:%d", hostPort))
			if err != nil {
				return fail(fmt.Errorf("порт %d: %w", hostPort, err))
			}
			if !set.addListener(listener) {
				_ = listener.Close()
				return fail(fmt.Errorf("порт %d: прокси остановлен", hostPort))
			}
			go set.serve(listener, target)
		}
	}
	a.proxyLocks.Lock()
	if a.proxies == nil {
		a.proxies = make(map[string]*proxySet)
	}
	a.proxies[mc.ID] = set
	a.proxyLocks.Unlock()
	return nil
}

func (a *Agent) closeProxies(id string) {
	a.proxyLocks.Lock()
	set := a.proxies[id]
	delete(a.proxies, id)
	a.proxyLocks.Unlock()
	if set != nil {
		set.close()
	}
}

// ---------- контейнеры ----------

// restoreState решает, каким показать контейнер при старте гостя. Автозапуска
// нет: контейнеры всегда загружаются остановленными, запуск — вручную.
func restoreState(desired string) string {
	if desired == "created" {
		return "created"
	}
	return "exited"
}

func (a *Agent) markContainersLoaded() {
	a.readyOnce.Do(func() {
		if a.containersReady != nil {
			close(a.containersReady)
		}
	})
}

func (a *Agent) restoreContainers() {
	defer a.markContainersLoaded()
	list, err := a.client.Containers(a.ctx)
	if err != nil {
		say("ошибка: список контейнеров containerd: %v", err)
		return
	}
	loaded := 0
	for _, c := range list {
		info, ierr := c.Info(a.ctx)
		if ierr != nil {
			log.Printf("контейнер %s: %v", c.ID(), ierr)
			continue
		}
		if info.Labels["stead.managed"] != "1" {
			continue
		}
		created, _ := strconv.ParseInt(info.Labels["stead.created"], 10, 64)
		mc := &managedContainer{
			ID:            c.ID(),
			State:         "created",
			Created:       created,
			Desired:       info.Labels["stead.desired"],
			NetNS:         info.Labels["stead.netns"],
			NetMode:       info.Labels["stead.netmode"],
			StartedAt:     info.Labels["stead.started_at"],
			FinishedAt:    info.Labels["stead.finished_at"],
			RestartPolicy: info.Labels["stead.restart"],
			Name:          info.Labels["stead.name"],
			ImageRef:      info.Labels["stead.image"],
			Ports:         trimPortsJSON(info.Labels["stead.ports"]),
			Labels:        map[string]string{},
			RestartMaxRetries: func() int {
				n, _ := strconv.Atoi(info.Labels["stead.restart_max"])
				return n
			}(),
			RestartCount: func() int {
				n, _ := strconv.Atoi(info.Labels["stead.restart_count"])
				return n
			}(),
		}
		if cfg, ok := parseContainerConfig(info.Labels); ok {
			mc.applyConfig(cfg)
			if mc.RestartPolicy == "" {
				mc.RestartPolicy = "no"
			}
		}
		if mc.Name == "" {
			mc.Name = c.ID()[:12]
		}
		if mc.ImageRef == "" {
			mc.ImageRef = info.Labels["stead.image"]
		}
		if len(mc.Ports) == 0 {
			mc.Ports = trimPortsJSON(info.Labels["stead.ports"])
		}
		if mc.NetMode == "" {
			mc.NetMode = "bridge"
		}
		if mc.NetNS == "" {
			mc.NetNS = "st-" + mc.ID[:8]
		}
		if mc.RestartPolicy == "" {
			mc.RestartPolicy = "no"
		}
		if mc.Desired == "" {
			mc.Desired = "running"
		}
		if mc.LogConfig.Type == "" {
			mc.LogConfig = LogConfigSpec{Type: "json-file"}
		}
		if mc.Hostname == "" {
			mc.Hostname = shortHostname(mc.Name)
		}
		if code, err := strconv.Atoi(info.Labels["stead.exit_code"]); err == nil {
			mc.ExitCode = code
		}
		a.mu.Lock()
		a.containers[mc.ID] = mc
		a.mu.Unlock()
		loaded++
		mc.State = restoreState(mc.Desired)
	}
	// Старые автоматические тома образов переносим в формат image-XXXXXXXX,
	// пока контейнеры остановлены и каталоги томов не используются.
	a.migrateLegacyImageVolumes()
	// Метаданные всех контейнеров загружены — список Docker API теперь честный.
	a.markContainersLoaded()
	say("контейнеры загружены: %d, автозапуска нет", loaded)
}

func (a *Agent) startContainer(mc *managedContainer) (bool, error) {
	a.mu.Lock()
	if mc.State == "running" && mc.Task != nil {
		a.mu.Unlock()
		return true, nil
	}
	mc.Stopping = false
	mc.Restarting = false
	a.mu.Unlock()
	if err := a.checkStartPortConflict(mc); err != nil {
		return false, err
	}
	if err := ensureMountDirs(mc.Mounts); err != nil {
		return false, err
	}
	if err := a.syncContainerSpecMounts(mc); err != nil {
		log.Printf("контейнер %s: обновление монтирований в spec: %v", mc.Name, err)
	}

	container, err := a.client.LoadContainer(a.ctx, mc.ID)
	if err != nil {
		return false, fmt.Errorf("containerd: %w", err)
	}
	if oldTask, terr := container.Task(a.ctx, nil); terr == nil {
		_, _ = oldTask.Delete(a.ctx, containerd.WithProcessKill)
	}

	a.netMu.Lock()
	err = a.ensureContainerNetworkLocked(mc)
	netMode := canonicalNetworkName(mc.NetMode)
	a.netMu.Unlock()
	if err != nil {
		return false, err
	}
	a.refreshNetworkHosts(netMode)

	dir := filepath.Join(steadContainerDir, mc.ID)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return false, err
	}
	logWriter, err := newSessionLogWriter(stateDir, mc.ID, loadLogSettingsFile(stateDir))
	if err != nil {
		return false, fmt.Errorf("лог контейнера: %w", err)
	}
	sessionID := logWriter.sessionID
	removeFailedSession := func() {
		_ = logWriter.Close()
		sdir := sessionsDir(stateDir, mc.ID)
		for _, path := range append(sessionLogFiles(sdir, sessionID), sessionJSONPath(sdir, sessionID)) {
			_ = os.Remove(path)
		}
	}
	var taskIO cio.IO
	var stdinR io.Reader
	var stdinW *io.PipeWriter
	if mc.OpenStdin || mc.AttachStdin || mc.Tty {
		pr, pw := io.Pipe()
		stdinR = pr
		stdinW = pw
		a.storeContainerStdin(mc.ID, pw)
	}
	outWriter := &containerOutputWriter{a: a, id: mc.ID, log: logWriter}
	creator := func(cid string) (cio.IO, error) {
		streamOpts := []cio.Opt{cio.WithStreams(stdinR, outWriter, outWriter), cio.WithFIFODir("/run/containerd/fifo")}
		if mc.Tty {
			streamOpts = append(streamOpts, cio.WithTerminal)
		}
		ioCreate := cio.NewCreator(streamOpts...)
		var ioErr error
		taskIO, ioErr = ioCreate(cid)
		return taskIO, ioErr
	}
	task, err := container.NewTask(a.ctx, creator)
	if err != nil {
		removeFailedSession()
		a.cleanupContainerIO(mc.ID, stdinW, nil)
		return false, fmt.Errorf("создание задачи: %w", err)
	}
	statusC, err := task.Wait(a.ctx)
	if err != nil {
		_, _ = task.Delete(a.ctx, containerd.WithProcessKill)
		removeFailedSession()
		a.cleanupContainerIO(mc.ID, stdinW, nil)
		return false, fmt.Errorf("ожидание задачи: %w", err)
	}
	a.mu.Lock()
	mc.Task = task
	mc.IO = taskIO
	mc.Log = logWriter
	mc.SessionID = sessionID
	mc.State = "created"
	mc.ExitCode = 0
	mc.Restarting = false
	mc.Stopping = false
	a.mu.Unlock()
	if err := task.Start(a.ctx); err != nil {
		a.mu.Lock()
		mc.Task = nil
		mc.IO = nil
		mc.Log = nil
		mc.SessionID = 0
		mc.State = "exited"
		a.mu.Unlock()
		_, _ = task.Delete(a.ctx, containerd.WithProcessKill)
		removeFailedSession()
		a.cleanupContainerIO(mc.ID, stdinW, nil)
		return false, fmt.Errorf("запуск задачи: %w", err)
	}
	a.mu.Lock()
	mc.State = "running"
	mc.Desired = "running"
	mc.StartedAt = nowRFC3339Nano()
	mc.FinishedAt = ""
	startedAt := mc.StartedAt
	a.mu.Unlock()
	if err := writeSessionStart(stateDir, mc.ID, sessionID, startedAt); err != nil {
		log.Printf("сеанс %d %s: %v", sessionID, mc.Name, err)
	}
	if err := a.startProxies(mc); err != nil {
		// Задачу убиваем; waitTask/finishTask закроет писатель и зафиксирует
		// код выхода и конец сеанса (без запуска waitTask состояние осталось
		// бы running навсегда).
		_ = task.Kill(a.ctx, syscall.SIGKILL)
		go a.waitTask(mc, task, statusC, stdinW)
		return false, err
	}
	_, _ = container.SetLabels(a.ctx, map[string]string{
		"stead.desired":     "running",
		"stead.started_at":  startedAt,
		"stead.finished_at": "",
	})
	mc.Desired = "running"
	a.recordEvent("container", "start", mc.ID,
		map[string]string{"name": mc.Name, "image": mc.ImageRef, "session": strconv.Itoa(sessionID)},
		fmt.Sprintf("запущен контейнер %s (сеанс %d)", mc.Name, sessionID))

	a.startHealthcheck(mc)
	go a.waitTask(mc, task, statusC, stdinW)
	return false, nil
}

func (a *Agent) waitTask(mc *managedContainer, task containerd.Task, statusC <-chan containerd.ExitStatus, stdinW *io.PipeWriter) {
	status := <-statusC
	code := 0
	if exitCode, _, err := status.Result(); err == nil {
		code = int(exitCode)
	}
	a.deleteTask(task)
	a.cleanupContainerIO(mc.ID, stdinW, task)
	a.finishTask(mc, task, &code)
}

// deleteTask убирает задачу containerd. Вызывается и из waitTask, и из
// stopContainer/removeContainer (идемпотентно): иначе container.Delete видит
// ещё живую задачу и падает «cannot delete running task».
func (a *Agent) deleteTask(task containerd.Task) {
	if task == nil {
		return
	}
	for attempt := 0; attempt < 20; attempt++ {
		_, err := task.Delete(context.Background(), containerd.WithProcessKill)
		if err == nil || errdefs.IsNotFound(err) {
			return
		}
		_ = task.Kill(context.Background(), syscall.SIGKILL)
		time.Sleep(200 * time.Millisecond)
	}
	log.Printf("не удалось удалить задачу: %v", task.ID())
}

// ---------- безопасная остановка и удаление ----------

func (a *Agent) finishTask(mc *managedContainer, task containerd.Task, code *int) {
	a.mu.Lock()
	if mc.Task != task {
		a.mu.Unlock()
		return
	}
	mc.Task = nil
	finishedAt := nowRFC3339Nano()
	mc.FinishedAt = finishedAt
	if code != nil {
		mc.ExitCode = *code
	}
	exitCode := mc.ExitCode
	restartCount := mc.RestartCount
	restart := shouldRestartAfterExit(mc.RestartPolicy, exitCode, restartCount, mc.RestartMaxRetries, mc.Desired, mc.Stopping)
	if restart {
		mc.RestartCount = restartCount + 1
		mc.Restarting = true
		mc.State = "restarting"
	} else {
		mc.Restarting = false
		mc.State = "exited"
	}
	newCount := mc.RestartCount
	sessionID := mc.SessionID
	logFile := mc.Log
	mc.Log = nil
	taskIO := mc.IO
	mc.IO = nil
	a.mu.Unlock()

	a.stopHealthcheck(mc)
	if taskIO != nil {
		taskIO.Cancel()
		_ = taskIO.Close()
	}
	if logFile != nil {
		_ = logFile.Close()
	}
	if sessionID > 0 {
		if err := finishLogSessionAt(stateDir, mc.ID, sessionID, finishedAt, exitCode); err != nil {
			log.Printf("сеанс %d %s: %v", sessionID, mc.Name, err)
		}
	}
	a.closeProxies(mc.ID)
	a.updateContainerLabel(mc, "stead.finished_at", finishedAt)
	a.updateContainerLabel(mc, "stead.exit_code", strconv.Itoa(exitCode))
	a.updateContainerLabel(mc, "stead.restart_count", strconv.Itoa(newCount))
	attrs := map[string]string{
		"name":     mc.Name,
		"image":    mc.ImageRef,
		"exitCode": strconv.Itoa(exitCode),
	}
	if sessionID > 0 {
		attrs["session"] = strconv.Itoa(sessionID)
	}
	if restart {
		attrs["restarting"] = "1"
	}
	a.recordEvent("container", "die", mc.ID, attrs,
		fmt.Sprintf("контейнер %s завершился с кодом %d%s", mc.Name, exitCode, map[bool]string{true: " — перезапуск", false: ""}[restart]))
	go a.pruneLogsNow()
	if restart {
		say("контейнер %s завершился с кодом %d — перезапуск %d/%s (%s)", mc.Name, exitCode, newCount, restartLimitText(mc.RestartPolicy, mc.RestartMaxRetries), mc.RestartPolicy)
		a.scheduleRestart(mc, newCount)
	}
}

func restartLimitText(policy string, maxRetries int) string {
	if policy != "on-failure" {
		return "∞"
	}
	if maxRetries == 0 {
		return "∞"
	}
	return strconv.Itoa(maxRetries)
}

// shouldRestartAfterExit решает, перезапускать ли контейнер после выхода
// процесса. Явная остановка (Stopping или Desired=stopped) перезапуск
// отменяет; on-failure реагирует только на ненулевой код и считает попытки
// до MaximumRetryCount (0 — без ограничения); always/unless-stopped
// перезапускают при любом коде, пока контейнер не остановлен пользователем.
func shouldRestartAfterExit(policy string, exitCode, restartCount, maxRetries int, desired string, stopping bool) bool {
	if stopping || desired == "stopped" {
		return false
	}
	switch policy {
	case "always", "unless-stopped":
		return true
	case "on-failure":
		if exitCode == 0 {
			return false
		}
		if maxRetries > 0 && restartCount >= maxRetries {
			return false
		}
		return true
	default:
		return false
	}
}

var restartBackoffBase = 500 * time.Millisecond

const restartBackoffCap = 30 * time.Second

func restartBackoff(attempt int) time.Duration {
	if attempt < 1 {
		attempt = 1
	}
	delay := restartBackoffBase
	for i := 1; i < attempt; i++ {
		delay *= 2
		if delay >= restartBackoffCap {
			return restartBackoffCap
		}
	}
	if delay > restartBackoffCap {
		return restartBackoffCap
	}
	return delay
}

func (a *Agent) updateContainerLabel(mc *managedContainer, key, value string) {
	container, err := a.client.LoadContainer(a.ctx, mc.ID)
	if err != nil {
		return
	}
	if _, err := container.SetLabels(a.ctx, map[string]string{key: value}); err != nil {
		log.Printf("метка %s %s: %v", key, mc.Name, err)
	}
}

func (a *Agent) resetRestartCount(mc *managedContainer) {
	a.mu.Lock()
	mc.RestartCount = 0
	a.mu.Unlock()
	a.updateContainerLabel(mc, "stead.restart_count", "0")
}

func (a *Agent) cancelRestart(mc *managedContainer) {
	a.mu.Lock()
	mc.Stopping = true
	mc.Restarting = false
	if mc.State == "restarting" {
		mc.State = "exited"
	}
	a.mu.Unlock()
}

func (a *Agent) scheduleRestart(mc *managedContainer, attempt int) {
	delay := restartBackoff(attempt)
	go func() {
		time.Sleep(delay)
		a.mu.Lock()
		if a.containers[mc.ID] != mc || !mc.Restarting || mc.Stopping || mc.Desired == "stopped" || mc.State == "running" {
			if mc.State == "restarting" {
				mc.State = "exited"
			}
			mc.Restarting = false
			a.mu.Unlock()
			return
		}
		mc.Stopping = false
		a.mu.Unlock()
		if _, err := a.startContainer(mc); err != nil {
			log.Printf("перезапуск %s: %v", mc.Name, err)
			a.mu.Lock()
			if a.containers[mc.ID] != mc || mc.Stopping || mc.Desired == "stopped" {
				mc.Restarting = false
				if mc.State == "restarting" {
					mc.State = "exited"
				}
				a.mu.Unlock()
				return
			}
			policy := mc.RestartPolicy
			count := mc.RestartCount
			maxRetries := mc.RestartMaxRetries
			retry := policy == "always" || policy == "unless-stopped" ||
				(policy == "on-failure" && (maxRetries == 0 || count < maxRetries))
			if retry {
				mc.RestartCount = count + 1
				mc.Restarting = true
				mc.State = "restarting"
				nextCount := mc.RestartCount
				a.mu.Unlock()
				a.updateContainerLabel(mc, "stead.restart_count", strconv.Itoa(nextCount))
				a.scheduleRestart(mc, nextCount)
				return
			}
			mc.Restarting = false
			mc.State = "exited"
			a.mu.Unlock()
			say("контейнер %s не перезапущен: %v", mc.Name, err)
			return
		}
		say("контейнер %s перезапущен (попытка %d)", mc.Name, attempt)
	}()
}

func (a *Agent) stopContainer(mc *managedContainer, timeout time.Duration, setDesiredStopped bool) error {
	a.mu.Lock()
	mc.Stopping = true
	mc.Restarting = false
	if mc.State == "restarting" {
		mc.State = "exited"
	}
	task := mc.Task
	state := mc.State
	signal := mc.StopSignalValue
	if signal == 0 {
		signal = syscall.SIGTERM
	}
	signalName := mc.StopSignal
	if signalName == "" {
		signalName = "SIGTERM"
	}
	a.mu.Unlock()
	if task == nil || state != "running" {
		a.closeProxies(mc.ID)
		a.stopHealthcheck(mc)
		if setDesiredStopped {
			a.setDesiredLabel(mc, "stopped")
		}
		return nil
	}
	a.stopHealthcheck(mc)
	if timeout <= 0 {
		if err := task.Kill(a.ctx, syscall.SIGKILL); err != nil && !errdefs.IsNotFound(err) {
			log.Printf("SIGKILL %s: %v", mc.Name, err)
		}
		deadline := time.Now().Add(5 * time.Second)
		for time.Now().Before(deadline) {
			st, err := task.Status(a.ctx)
			if err != nil {
				if errdefs.IsNotFound(err) {
					a.finishTask(mc, task, nil)
					if setDesiredStopped {
						a.setDesiredLabel(mc, "stopped")
					}
					return nil
				}
				break
			}
			if st.Status != containerd.Running && st.Status != containerd.Created && st.Status != containerd.Paused {
				code := int(st.ExitStatus)
				a.deleteTask(task)
				a.finishTask(mc, task, &code)
				if setDesiredStopped {
					a.setDesiredLabel(mc, "stopped")
				}
				return nil
			}
			time.Sleep(200 * time.Millisecond)
		}
		return errors.New("задача не остановилась")
	}
	if err := task.Kill(a.ctx, signal); err != nil && !errdefs.IsNotFound(err) {
		log.Printf("%s %s: %v", signalName, mc.Name, err)
	}
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		st, err := task.Status(a.ctx)
		if err != nil {
			if errdefs.IsNotFound(err) {
				a.finishTask(mc, task, nil)
				if setDesiredStopped {
					a.setDesiredLabel(mc, "stopped")
				}
				return nil
			}
			break
		}
		if st.Status != containerd.Running && st.Status != containerd.Created && st.Status != containerd.Paused {
			code := int(st.ExitStatus)
			a.deleteTask(task)
			a.finishTask(mc, task, &code)
			if setDesiredStopped {
				a.setDesiredLabel(mc, "stopped")
			}
			return nil
		}
		time.Sleep(200 * time.Millisecond)
	}
	if err := task.Kill(a.ctx, syscall.SIGKILL); err != nil && !errdefs.IsNotFound(err) {
		log.Printf("SIGKILL %s: %v", mc.Name, err)
	}
	deadline = time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		st, err := task.Status(a.ctx)
		if err != nil {
			if errdefs.IsNotFound(err) {
				a.finishTask(mc, task, nil)
				if setDesiredStopped {
					a.setDesiredLabel(mc, "stopped")
				}
				return nil
			}
			break
		}
		if st.Status != containerd.Running && st.Status != containerd.Created && st.Status != containerd.Paused {
			code := int(st.ExitStatus)
			a.deleteTask(task)
			a.finishTask(mc, task, &code)
			if setDesiredStopped {
				a.setDesiredLabel(mc, "stopped")
			}
			return nil
		}
		time.Sleep(200 * time.Millisecond)
	}
	return errors.New("задача не остановилась")
}

func (a *Agent) setDesiredLabel(mc *managedContainer, desired string) {
	mc.Desired = desired
	container, err := a.client.LoadContainer(a.ctx, mc.ID)
	if err != nil {
		return
	}
	if _, err := container.SetLabels(a.ctx, map[string]string{"stead.desired": desired}); err != nil {
		log.Printf("метка desired %s: %v", mc.Name, err)
	}
}

func (a *Agent) quiesceAll() {
	a.mu.Lock()
	list := make([]*managedContainer, 0, len(a.containers))
	for _, mc := range a.containers {
		list = append(list, mc)
	}
	a.mu.Unlock()
	sort.Slice(list, func(i, j int) bool { return list[i].Name < list[j].Name })
	// Все контейнеры получают SIGTERM одновременно: иначе 13 контейнеров с
	// пятисекундным ожиданием каждый растягивают выключение ВМ на сотню секунд.
	var wg sync.WaitGroup
	for _, mc := range list {
		wg.Add(1)
		go func(mc *managedContainer) {
			defer wg.Done()
			if err := a.stopContainer(mc, 5*time.Second, false); err != nil {
				log.Printf("quiesce %s: %v", mc.Name, err)
			}
		}(mc)
	}
	wg.Wait()
	syscall.Sync()
}
