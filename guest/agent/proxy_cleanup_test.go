package main

import (
	"fmt"
	"io"
	"net"
	"testing"
	"time"
)

func freePort(t *testing.T) int {
	t.Helper()
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("не удалось занять свободный порт: %v", err)
	}
	port := listener.Addr().(*net.TCPAddr).Port
	_ = listener.Close()
	return port
}

func TestCloseProxiesDropsActiveConnectionsAndFreesPort(t *testing.T) {
	upstream, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("upstream: %v", err)
	}
	defer upstream.Close()
	accepted := make(chan net.Conn, 1)
	go func() {
		conn, err := upstream.Accept()
		if err == nil {
			accepted <- conn
		}
	}()
	upstreamPort := upstream.Addr().(*net.TCPAddr).Port
	hostPort := freePort(t)

	a := &Agent{proxies: make(map[string]*proxySet)}
	mc := &managedContainer{
		ID:      "c1",
		NetMode: "host",
		Ports: []PortSpec{{
			PrivatePort: upstreamPort,
			PublicPort:  &hostPort,
			Type:        "tcp",
		}},
	}
	if err := a.startProxies(mc); err != nil {
		t.Fatalf("startProxies: %v", err)
	}
	client, err := net.DialTimeout("tcp4", fmt.Sprintf("127.0.0.1:%d", hostPort), 2*time.Second)
	if err != nil {
		t.Fatalf("dial proxy: %v", err)
	}
	defer client.Close()
	var upConn net.Conn
	select {
	case upConn = <-accepted:
	case <-time.After(2 * time.Second):
		t.Fatalf("прокси не подключился к upstream")
	}
	defer upConn.Close()
	if _, err := client.Write([]byte("ping")); err != nil {
		t.Fatalf("write client: %v", err)
	}
	buf := make([]byte, 4)
	_ = upConn.SetReadDeadline(time.Now().Add(2 * time.Second))
	if _, err := io.ReadFull(upConn, buf); err != nil {
		t.Fatalf("upstream read: %v", err)
	}
	if string(buf) != "ping" {
		t.Fatalf("upstream получил %q, ждали ping", buf)
	}

	// Остановка контейнера: старое соединение должно закрыться, порт — освободиться.
	a.closeProxies(mc.ID)
	_ = client.SetReadDeadline(time.Now().Add(2 * time.Second))
	if _, err := client.Read(make([]byte, 1)); err == nil {
		t.Fatalf("старое соединение осталось открытым после closeProxies")
	}

	rebound, err := net.Listen("tcp4", fmt.Sprintf("0.0.0.0:%d", hostPort))
	if err != nil {
		t.Fatalf("порт %d не освобождён после closeProxies: %v", hostPort, err)
	}
	_ = rebound.Close()

	mc2 := &managedContainer{
		ID:      "c2",
		NetMode: "host",
		Ports: []PortSpec{{
			PrivatePort: upstreamPort,
			PublicPort:  &hostPort,
			Type:        "tcp",
		}},
	}
	if err := a.startProxies(mc2); err != nil {
		t.Fatalf("новый контейнер не смог занять порт %d: %v", hostPort, err)
	}
	a.closeProxies(mc2.ID)
}

func freeUDPPort(t *testing.T) int {
	t.Helper()
	conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatalf("не удалось занять свободный UDP-порт: %v", err)
	}
	port := conn.LocalAddr().(*net.UDPAddr).Port
	_ = conn.Close()
	return port
}

func TestUDPProxyForwardsDatagramsAndFreesPort(t *testing.T) {
	// upstream — «контейнер», отвечающий эхом на UDP.
	upstream, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatalf("upstream: %v", err)
	}
	defer upstream.Close()
	go func() {
		buf := make([]byte, 2048)
		for {
			n, addr, rerr := upstream.ReadFromUDP(buf)
			if rerr != nil {
				return
			}
			_, _ = upstream.WriteToUDP(buf[:n], addr)
		}
	}()
	upstreamPort := upstream.LocalAddr().(*net.UDPAddr).Port
	hostPort := freeUDPPort(t)

	a := &Agent{proxies: make(map[string]*proxySet)}
	mc := &managedContainer{
		ID:      "u1",
		NetMode: "host",
		Ports: []PortSpec{{
			PrivatePort: upstreamPort,
			PublicPort:  &hostPort,
			Type:        "udp",
		}},
	}
	if err := a.startProxies(mc); err != nil {
		t.Fatalf("startProxies: %v", err)
	}
	client, err := net.DialUDP("udp4", nil, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: hostPort})
	if err != nil {
		t.Fatalf("dial proxy: %v", err)
	}
	defer client.Close()
	if _, err := client.Write([]byte("ping")); err != nil {
		t.Fatalf("write client: %v", err)
	}
	_ = client.SetReadDeadline(time.Now().Add(2 * time.Second))
	buf := make([]byte, 16)
	n, err := client.Read(buf)
	if err != nil {
		t.Fatalf("ответ через UDP-прокси не пришёл: %v", err)
	}
	if string(buf[:n]) != "ping" {
		t.Fatalf("прокси вернул %q, ждали ping", buf[:n])
	}

	// Остановка контейнера освобождает UDP-порт.
	a.closeProxies(mc.ID)
	rebound, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4zero, Port: hostPort})
	if err != nil {
		t.Fatalf("UDP-порт %d не освобождён после closeProxies: %v", hostPort, err)
	}
	_ = rebound.Close()
}
