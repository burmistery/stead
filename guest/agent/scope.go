package main

// Доступ к Docker API ограничен владением объектами (решение владельца 19.12):
// приложение (loopback-проброс через eth0) имеет полный доступ, контейнер
// группы G управляет только объектами своей группы, общие ресурсы гостя
// (образы, тома) доступны ему только на чтение; всё остальное — 403 с
// объяснением и записью в журнал. Контейнеры без группы отсекаются ещё
// правилом iptables, здесь вторая линия защиты.

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/containerd/errdefs"
)

type callerScopeKey struct{}

// Метка контейнера «Доступ к Docker API» (настройка контейнера в Stead):
// значение "full" даёт контейнеру полный доступ к Docker API движка, как у
// приложения (кроме служебных маршрутов /_stead/*), — нужен Portainer и
// другим клиентам Docker API. По умолчанию контейнер группы управляет только
// объектами своей группы.
const (
	dockerAPIAccessLabel = "stead.dockerApi"
	dockerAPIAccessFull  = "full"
)

func isTrustedAPIContainer(labels map[string]string) bool {
	return strings.EqualFold(strings.TrimSpace(labels[dockerAPIAccessLabel]), dockerAPIAccessFull)
}

// callerScope — кто обращается к Docker API: приложение или контейнер группы.
type callerScope struct {
	admin       bool
	group       string
	containerID string
	ip          string
	// trusted — контейнеру включена настройка «Доступ к Docker API»:
	// полный доступ к Docker API движка, кроме /_stead/*.
	trusted bool
	// denied — источник принадлежит мосту/контейнеру, но не группе (безгрупповой
	// контейнер или неизвестный адрес в подсети контейнеров): доступ запрещён.
	denied bool
	reason string
}

// fullAccess — полный доступ к Docker API: приложение (loopback) или
// контейнер с включённой настройкой «Доступ к Docker API».
func (s callerScope) fullAccess() bool { return s.admin || s.trusted }

func scopeFromContext(r *http.Request) callerScope {
	if value, ok := r.Context().Value(callerScopeKey{}).(callerScope); ok {
		return value
	}
	// Прямой вызов обработчика в тестах без ServeHTTP — полный доступ.
	return callerScope{admin: true}
}

// requestRemoteIP возвращает адрес клиента без порта.
func requestRemoteIP(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		host = r.RemoteAddr
	}
	if i := strings.IndexByte(host, '%'); i >= 0 {
		host = host[:i]
	}
	return strings.TrimSpace(host)
}

// callerScopeFor определяет права по адресу источника. Приложение ходит
// через hostfwd 127.0.0.1 телефона (в госте это адрес slirp/eth0) или
// локально; контейнеры — со своих адресов на мостах.
func (a *Agent) callerScopeFor(r *http.Request) callerScope {
	ip := requestRemoteIP(r)
	if ip == "" {
		return callerScope{admin: true, ip: ip}
	}
	parsed := net.ParseIP(ip)
	if parsed == nil || parsed.IsLoopback() {
		return callerScope{admin: true, ip: ip}
	}

	a.netMu.Lock()
	a.ensureNetworkMapsLocked()
	networks := make(map[string]*NetworkSpec, len(a.networks))
	for name, spec := range a.networks {
		networks[name] = spec
	}
	ips := make(map[string]map[string]string, len(a.networkIPs))
	for name, byContainer := range a.networkIPs {
		copied := make(map[string]string, len(byContainer))
		for id, addr := range byContainer {
			copied[id] = addr
		}
		ips[name] = copied
	}
	a.netMu.Unlock()

	type authContainer struct {
		netMode string
		name    string
		trusted bool
	}
	a.mu.Lock()
	containers := make(map[string]authContainer, len(a.containers))
	for id, mc := range a.containers {
		containers[id] = authContainer{netMode: mc.NetMode, name: mc.Name, trusted: isTrustedAPIContainer(mc.Labels)}
	}
	a.mu.Unlock()

	for network, byContainer := range ips {
		for id, addr := range byContainer {
			if addr != ip {
				continue
			}
			mc, ok := containers[id]
			if !ok {
				continue
			}
			mode := canonicalNetworkName(mc.netMode)
			spec := networks[mode]
			if mode == network && spec != nil && spec.Driver == "bridge" &&
				mode != "bridge" && mode != "host" && mode != "none" {
				return callerScope{group: mode, containerID: id, ip: ip, trusted: mc.trusted}
			}
			// Контейнер без группы (или без известной группы) — API ему закрыт.
			return callerScope{denied: true, containerID: id, ip: ip,
				reason: "контейнер без группы не может обращаться к Docker API движка"}
		}
	}

	// Адрес не принадлежит известному контейнеру. Если он из подсети любого
	// моста — это неизвестный жилец контейнерной сети, тоже отказ (fail closed).
	if networkContainsIP(configBridgeSubnet, parsed) {
		return callerScope{denied: true, ip: ip,
			reason: "адрес из сети контейнеров без группы не может обращаться к Docker API движка"}
	}
	for _, spec := range networks {
		if spec.Driver == "bridge" && spec.Subnet != "" && networkContainsIP(spec.Subnet, parsed) {
			return callerScope{denied: true, ip: ip,
				reason: "неизвестный адрес в сети контейнеров не может обращаться к Docker API движка"}
		}
	}
	return callerScope{admin: true, ip: ip}
}

func networkContainsIP(cidr string, ip net.IP) bool {
	if cidr == "" || ip == nil {
		return false
	}
	_, network, err := net.ParseCIDR(cidr)
	if err != nil {
		return false
	}
	return network.Contains(ip)
}

// forbidAPI пишет отказ в журнал и отвечает 403 с понятным текстом.
func forbidAPI(w http.ResponseWriter, r *http.Request, scope callerScope, reason string) {
	log.Printf("Docker API: отказ (ip %s, группа %q): %s %s — %s", scope.ip, scope.group, r.Method, r.URL.Path, reason)
	dockerError(w, http.StatusForbidden, "доступ к Docker API ограничен: "+reason)
}

// dockerAPIPath снимает необязательный префикс версии Docker Engine API
// (/v1.45/...): Portainer и другие клиенты шлют версионированные пути, а
// маршрутизация и проверка прав агента работают с путём без префикса.
func dockerAPIPath(path string) string {
	if !strings.HasPrefix(path, "/v") {
		return path
	}
	rest := path[2:]
	slash := strings.IndexByte(rest, '/')
	if slash <= 0 {
		return path
	}
	parts := strings.Split(rest[:slash], ".")
	if len(parts) != 2 || !allDigits(parts[0]) || !allDigits(parts[1]) {
		return path
	}
	return rest[slash:]
}

func allDigits(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

// authorizeAPIRequest проверяет маршрут для контейнера группы. Возвращает
// true, если обработчик может выполняться (внутри он обязан фильтровать
// списки и проверять принадлежность объектов своей группе).
func (a *Agent) authorizeAPIRequest(w http.ResponseWriter, r *http.Request, scope callerScope) bool {
	path, method := dockerAPIPath(r.URL.Path), r.Method
	deny := func(reason string) bool {
		forbidAPI(w, r, scope, reason)
		return false
	}

	if scope.trusted && !strings.HasPrefix(path, "/_stead/") {
		// Настройка контейнера «Доступ к Docker API»: полный доступ к Docker
		// API движка, как у приложения; служебные маршруты Stead — только
		// приложению.
		return true
	}

	switch {
	case path == "/_ping" || path == "/version" || (path == "/info" && method == http.MethodGet):
		// /info нужен Portainer (и другим клиентам Docker API) при открытии
		// среды; счётчики контейнеров в ответе фильтруются по своей группе.
		return true
	case path == "/containers/json" && method == http.MethodGet:
		return true
	case path == "/containers/create" && method == http.MethodPost:
		return true
	case path == "/containers/prune":
		return deny("удаление остановленных контейнеров доступно только приложению")
	case strings.HasPrefix(path, "/containers/"):
		rest := strings.TrimPrefix(path, "/containers/")
		parts := strings.SplitN(rest, "/", 2)
		id := parts[0]
		if id == "" {
			return deny("не указан контейнер")
		}
		mc, err := a.resolveContainer(id)
		if err != nil {
			if errdefs.IsNotFound(err) || errdefs.IsInvalidArgument(err) {
				// Не найден или неоднозначен — пусть обработчик ответит 404/400.
				return true
			}
			return deny("контейнер недоступен")
		}
		if !mcInGroup(mc, scope.group) {
			return deny(fmt.Sprintf("контейнер %s принадлежит другой группе", mc.Name))
		}
		return true
	case strings.HasPrefix(path, "/exec/"):
		rest := strings.TrimPrefix(path, "/exec/")
		parts := strings.SplitN(rest, "/", 2)
		sess := a.lookupExec(parts[0])
		if sess == nil {
			return true // обработчик ответит 404
		}
		mc, err := a.resolveContainer(sess.ContainerID)
		if err != nil || !mcInGroup(mc, scope.group) {
			return deny("exec относится к контейнеру другой группы")
		}
		return true
	case path == "/networks" && method == http.MethodGet:
		return true
	case path == "/networks/create":
		return deny("создание сетей доступно только приложению")
	case strings.HasPrefix(path, "/networks/"):
		rest := strings.TrimPrefix(path, "/networks/")
		parts := strings.SplitN(rest, "/", 2)
		query := parts[0]
		action := ""
		if len(parts) == 2 {
			action = strings.Trim(parts[1], "/")
		}
		a.netMu.Lock()
		a.ensureNetworkMapsLocked()
		spec, err := a.resolveNetworkLocked(query)
		a.netMu.Unlock()
		if err != nil {
			return true // обработчик ответит 404
		}
		if spec.Name != scope.group {
			return deny(fmt.Sprintf("сеть %s принадлежит другой группе", spec.Name))
		}
		switch {
		case action == "" && method == http.MethodGet:
			return true
		case action == "" && method == http.MethodDelete:
			return deny("удаление сети группы доступно только приложению")
		case (action == "connect" || action == "disconnect") && method == http.MethodPost:
			return true
		default:
			return deny("операция с сетью недоступна контейнерам группы")
		}
	case path == "/images/json" && method == http.MethodGet:
		return true
	case (path == "/images/get" || path == "/images/save") && method == http.MethodGet:
		return true
	case strings.HasPrefix(path, "/images/"):
		if method == http.MethodGet {
			rest := strings.TrimPrefix(path, "/images/")
			if strings.HasSuffix(rest, "/json") || strings.HasSuffix(rest, "/get") {
				return true
			}
		}
		return deny("образы доступны только для чтения (list/inspect); создание, загрузка и удаление образов запрещены")
	case path == "/volumes" && method == http.MethodGet:
		return true
	case strings.HasPrefix(path, "/volumes/"):
		rest := strings.TrimPrefix(path, "/volumes/")
		parts := strings.SplitN(rest, "/", 2)
		action := ""
		if len(parts) == 2 {
			action = strings.Trim(parts[1], "/")
		}
		if method == http.MethodGet && action == "" {
			return true
		}
		if method == http.MethodGet && (action == "files" || action == "files/stat" || action == "files/content") {
			return true
		}
		return deny("тома доступны только для чтения (list/inspect); создание, удаление и изменение файлов томов запрещены")
	case path == "/events" || path == "/build" || strings.HasPrefix(path, "/system/") || strings.HasPrefix(path, "/_stead/"):
		return deny("системные данные, события, сборка и служебные маршруты доступны только приложению")
	default:
		return deny("маршрут доступен только приложению")
	}
}

func mcInGroup(mc *managedContainer, group string) bool {
	if mc == nil || group == "" {
		return false
	}
	return canonicalNetworkName(mc.NetMode) == group
}

// authorizeGroupCreate проверяет создание контейнера из группы: только
// непривилегированный контейнер в сети своей группы. Возвращает ошибку с
// понятным текстом для 403.
func (a *Agent) authorizeGroupCreate(req *CreateRequest, hostCfg *CreateHostConfig, scope callerScope) error {
	if hostCfg.Privileged {
		return errors.New("привилегированный контейнер может создать только приложение")
	}
	if err := authorizeGroupPortBindings(hostCfg); err != nil {
		return err
	}
	requested := ""
	if req.NetworkingConfig != nil {
		names := make([]string, 0, len(req.NetworkingConfig.EndpointsConfig))
		for name := range req.NetworkingConfig.EndpointsConfig {
			names = append(names, name)
		}
		if len(names) > 1 {
			return errors.New("контейнер группы может быть подключён только к одной сети — сети своей группы")
		}
		if len(names) == 1 {
			requested = names[0]
		}
	}
	mode := strings.TrimSpace(hostCfg.NetworkMode)
	if mode != "" && !strings.EqualFold(mode, "default") {
		if requested != "" && !strings.EqualFold(requested, mode) {
			if err := a.networkRefIsGroup(mode, scope.group); err != nil {
				return err
			}
		}
		requested = mode
	}
	if requested == "" || strings.EqualFold(requested, "default") {
		return nil // будет принудительно сеть своей группы
	}
	return a.networkRefIsGroup(requested, scope.group)
}

// networkRefIsGroup проверяет, что ссылка на сеть (имя или ID) — сеть группы.
func (a *Agent) networkRefIsGroup(ref, group string) error {
	lower := strings.ToLower(strings.TrimSpace(ref))
	switch lower {
	case "host", "none", "bridge", strings.ToLower(configBridgeName):
		return fmt.Errorf("сеть %s недоступна контейнеру группы: разрешена только сеть своей группы %s", ref, group)
	}
	a.netMu.Lock()
	a.ensureNetworkMapsLocked()
	spec, err := a.resolveNetworkLocked(ref)
	a.netMu.Unlock()
	if err != nil {
		return fmt.Errorf("сеть %s недоступна контейнеру группы: разрешена только сеть своей группы %s", ref, group)
	}
	if spec.Name != group {
		return fmt.Errorf("сеть %s принадлежит другой группе: контейнер группы %s может работать только в своей сети", spec.Name, group)
	}
	return nil
}

// authorizeGroupPortBindings не даёт контейнеру группы опубликовать
// служебные порты гостя (Docker API, канал управления и 2377): иначе через
// проброс на телефоне порт движка оказался бы доступен снаружи.
func authorizeGroupPortBindings(hostCfg *CreateHostConfig) error {
	reserved := map[int]bool{
		configGuestDockerPort:     true,
		configGuestControlPort:    true,
		configGuestDockerPort + 2: true, // 2377 — зарезервированный порт Swarm, закрыт и на хосте
	}
	for _, bindings := range hostCfg.PortBindings {
		for _, binding := range bindings {
			port, err := strconv.Atoi(strings.TrimSpace(binding.HostPort))
			if err != nil || port < 1 {
				continue
			}
			if reserved[port] {
				return fmt.Errorf("публикация порта %d запрещена: порт служебный (Docker API или управление гостем)", port)
			}
		}
	}
	return nil
}

// authorizeGroupMounts не даёт контейнеру группы монтировать пути гостя
// (bind), создавать новые тома и монтировать общие тома на запись: тома
// доступны контейнеру группы только для чтения.
func authorizeGroupMounts(mounts []MountSpec) error {
	for _, m := range mounts {
		if m.Type != "volume" || m.Name == "" {
			return errors.New("bind-монтирование путей гостя контейнеру группы запрещено")
		}
		root := filepath.Join(volumesDir, m.Name)
		if info, err := os.Stat(root); err != nil || !info.IsDir() {
			return fmt.Errorf("том %s не найден: контейнер группы может использовать только существующие тома (создание томов запрещено)", m.Name)
		}
		if !m.ReadOnly {
			return fmt.Errorf("том %s доступен контейнеру группы только для чтения (ReadOnly: true): общие тома гостя нельзя изменять", m.Name)
		}
	}
	return nil
}

// scopeContext возвращает копию запроса с правами вызывающего.
func scopeContext(r *http.Request, scope callerScope) *http.Request {
	return r.WithContext(context.WithValue(r.Context(), callerScopeKey{}, scope))
}
