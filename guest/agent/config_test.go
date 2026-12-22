package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"unicode/utf8"
)

func TestParseMounts(t *testing.T) {
	mounts, err := parseMounts(
		[]string{"data:/data:ro", "/host/dir:/opt/host"},
		[]CreateMount{{Type: "volume", Source: "cache", Target: "/cache"}},
	)
	if err != nil {
		t.Fatalf("parseMounts: %v", err)
	}
	if len(mounts) != 3 {
		t.Fatalf("ожидали 3 монтирования, получили %d", len(mounts))
	}
	byTarget := map[string]MountSpec{}
	for _, m := range mounts {
		byTarget[m.Target] = m
	}
	if m := byTarget["/data"]; m.Type != "volume" || m.Name != "data" || m.Source != "" || !m.ReadOnly {
		t.Fatalf("том data разобран неверно: %+v", m)
	}
	if m := byTarget["/opt/host"]; m.Type != "bind" || m.Source != "/host/dir" || m.ReadOnly {
		t.Fatalf("bind разобран неверно: %+v", m)
	}
	if m := byTarget["/cache"]; m.Type != "volume" || m.Name != "cache" {
		t.Fatalf("том cache разобран неверно: %+v", m)
	}
}

func TestParseMountsRejectsInvalid(t *testing.T) {
	cases := []struct {
		name   string
		binds  []string
		mounts []CreateMount
	}{
		{"нет двоеточия", []string{"data"}, nil},
		{"плохой том", []string{"../escape:/data"}, nil},
		{"относительный путь в Mounts bind", nil, []CreateMount{{Type: "bind", Source: "rel", Target: "/x"}}},
		{"служебный путь", []string{"data:/etc/hosts"}, nil},
		{"дубль пути", []string{"a:/data", "b:/data"}, nil},
		{"неизвестный тип", nil, []CreateMount{{Type: "tmpfs", Source: "x", Target: "/x"}}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := parseMounts(tc.binds, tc.mounts); err == nil {
				t.Fatalf("ожидали ошибку для %v / %+v", tc.binds, tc.mounts)
			}
		})
	}
}

func TestHostsFileContent(t *testing.T) {
	content := hostsFileContent("web", "172.20.0.2", []string{"db:172.20.0.3", "flat=10.0.0.1"})
	for _, want := range []string{
		"127.0.0.1\tlocalhost",
		"172.20.0.2\tweb",
		"172.20.0.3\tdb",
	} {
		if !strings.Contains(content, want) {
			t.Errorf("в hosts нет %q:\n%s", want, content)
		}
	}
	// Неверная запись ExtraHosts не должна ломать файл.
	bad := hostsFileContent("web", "", []string{"без-двоеточия"})
	if strings.Contains(bad, "без-двоеточия") {
		t.Errorf("неверный ExtraHosts попал в hosts: %s", bad)
	}
}

func TestNormalizeRestartPolicy(t *testing.T) {
	cases := []struct {
		name    string
		max     int
		want    RestartPolicySpec
		wantErr bool
	}{
		{"", 0, RestartPolicySpec{Name: "no"}, false},
		{"no", 0, RestartPolicySpec{Name: "no"}, false},
		{"always", 0, RestartPolicySpec{Name: "always"}, false},
		{"unless-stopped", 0, RestartPolicySpec{Name: "unless-stopped"}, false},
		{"on-failure", 3, RestartPolicySpec{Name: "on-failure", MaximumRetryCount: 3}, false},
		{"on-failure", -1, RestartPolicySpec{}, true},
		{"restart", 0, RestartPolicySpec{}, true},
	}
	for _, tc := range cases {
		got, err := normalizeRestartPolicy(tc.name, tc.max)
		if (err != nil) != tc.wantErr {
			t.Fatalf("normalizeRestartPolicy(%q, %d) err=%v, wantErr=%v", tc.name, tc.max, err, tc.wantErr)
		}
		if !tc.wantErr && got != tc.want {
			t.Errorf("normalizeRestartPolicy(%q, %d) = %+v, хотим %+v", tc.name, tc.max, got, tc.want)
		}
	}
}

func TestMergeEnvOverridesSameKey(t *testing.T) {
	got := mergeEnv([]string{"PATH=/bin", "A=1"}, []string{"A=2", "B=3"})
	want := []string{"PATH=/bin", "A=2", "B=3"}
	if strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("mergeEnv = %v, хотим %v", got, want)
	}
}

func TestContainerConfigRoundTrip(t *testing.T) {
	cfg := ContainerConfig{
		ImageRef:    "nginx:alpine",
		ImageID:     "sha256:abc",
		Cmd:         []string{"nginx", "-g", "daemon off;"},
		Entrypoint:  []string{"/docker-entrypoint.sh"},
		Env:         []string{"A=1"},
		User:        "1000:1000",
		Labels:      map[string]string{"com.example.x": "1"},
		Mounts:      []MountSpec{{Type: "volume", Name: "data", Target: "/data", ReadOnly: true}},
		Restart:     RestartPolicySpec{Name: "on-failure", MaximumRetryCount: 3},
		ShmSize:     128 << 20,
		Memory:      128 << 20,
		NanoCpus:    500_000_000,
		Privileged:  true,
		NetworkMode: "bridge",
		ExtraHosts:  []string{"db:172.20.0.3"},
		LogConfig:   LogConfigSpec{Type: "json-file", Config: map[string]string{"max-size": "10m"}},
		Ports:       []PortSpec{{PrivatePort: 80, PublicPort: intPtr(8080), Type: "tcp", HostIP: "127.0.0.1"}},
	}
	raw, err := json.Marshal(cfg)
	if err != nil {
		t.Fatal(err)
	}
	parsed, ok := parseContainerConfig(map[string]string{"stead.config": string(raw)})
	if !ok {
		t.Fatalf("parseContainerConfig не разобрал %s", raw)
	}
	if parsed.Restart != cfg.Restart || parsed.Memory != cfg.Memory || parsed.NanoCpus != cfg.NanoCpus ||
		!parsed.Privileged || parsed.User != cfg.User || len(parsed.Mounts) != 1 ||
		parsed.Mounts[0].Name != "data" || !parsed.Mounts[0].ReadOnly || parsed.Ports[0].HostIP != "127.0.0.1" {
		t.Fatalf("конфиг после разбора отличается: %+v", parsed)
	}
}

func TestCheckStartPortConflict(t *testing.T) {
	otherPort := 8080
	selfPort := 8080
	a := &Agent{containers: map[string]*managedContainer{
		"other": {ID: "other", Name: "web", State: "running", Ports: []PortSpec{{PrivatePort: 80, PublicPort: &otherPort, Type: "tcp"}}},
		"self":  {ID: "self", Name: "api", State: "exited", Ports: []PortSpec{{PrivatePort: 80, PublicPort: &selfPort, Type: "tcp"}}},
	}}
	err := a.checkStartPortConflict(a.containers["self"])
	if err == nil {
		t.Fatal("ожидали конфликт порта 8080")
	}
	if !strings.Contains(err.Error(), "web") || !strings.Contains(err.Error(), "8080") {
		t.Fatalf("непонятная ошибка конфликта: %v", err)
	}
	// Остановленный контейнер не занимает порт.
	a.containers["other"].State = "exited"
	if err := a.checkStartPortConflict(a.containers["self"]); err != nil {
		t.Fatalf("остановленный контейнер не должен конфликтовать: %v", err)
	}
	// Служебный порт ядра.
	servicePort := configGuestDockerPort
	a.containers["self"].Ports = []PortSpec{{PrivatePort: 80, PublicPort: &servicePort, Type: "tcp"}}
	if err := a.checkStartPortConflict(a.containers["self"]); err == nil {
		t.Fatal("ожидали конфликт со служебным портом")
	}
}

func TestRemoveContainerVolumesKeepsShared(t *testing.T) {
	root := t.TempDir()
	saved := volumesDir
	volumesDir = root
	defer func() { volumesDir = saved }()

	mustMkdir := func(name string) string {
		path := filepath.Join(root, name)
		if err := os.MkdirAll(path, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(path, "f"), []byte("x"), 0o644); err != nil {
			t.Fatal(err)
		}
		return path
	}
	own := mustMkdir("own")
	shared := mustMkdir("shared")
	bind := mustMkdir("bind")

	victim := &managedContainer{ID: "v", Name: "victim", Mounts: []MountSpec{
		{Type: "volume", Name: "own", Target: "/own"},
		{Type: "volume", Name: "shared", Target: "/shared"},
		{Type: "bind", Source: bind, Target: "/bind"},
	}}
	other := &managedContainer{ID: "o", Name: "other", Mounts: []MountSpec{
		{Type: "volume", Name: "shared", Target: "/shared"},
	}}
	a := &Agent{containers: map[string]*managedContainer{"v": victim, "o": other}}
	a.removeContainerVolumes(victim)
	if _, err := os.Stat(own); !os.IsNotExist(err) {
		t.Fatalf("том own должен быть удалён: %v", err)
	}
	if _, err := os.Stat(shared); err != nil {
		t.Fatalf("общий том shared удалён: %v", err)
	}
	if _, err := os.Stat(bind); err != nil {
		t.Fatalf("bind-каталог удалён: %v", err)
	}
}

func intPtr(v int) *int { return &v }

func TestContainerConfigLabelsChunkOversizedPortainer(t *testing.T) {
	// Похоже на portainer-ce: много встроенных переменных окружения и меток,
	// из-за которых JSON конфигурации раньше не помещался в метку 4096 байт.
	env := make([]string, 0, 80)
	for i := 0; i < 80; i++ {
		env = append(env, fmt.Sprintf("PORTAINER_IMAGE_DEFAULT_VARIABLE_%02d=%s", i, strings.Repeat("x", 70)))
	}
	imageLabels := map[string]string{}
	for i := 0; i < 30; i++ {
		imageLabels[fmt.Sprintf("org.opencontainers.image.example.label.%02d", i)] = strings.Repeat("y", 40)
	}
	cfg := ContainerConfig{
		ImageRef:  "portainer/portainer-ce:latest",
		Env:       env,
		Labels:    imageLabels,
		Restart:   RestartPolicySpec{Name: "no"},
		Ports:     []PortSpec{{PrivatePort: 9000, PublicPort: intPtr(9000), Type: "tcp"}},
		LogConfig: LogConfigSpec{Type: "json-file"},
	}
	labels := containerConfigLabels(cfg, false)
	if _, single := labels[configLabelKey]; single {
		t.Fatalf("длинный конфиг должен раскладываться на части, получили одну метку")
	}
	if len(labels) < 3 {
		t.Fatalf("ожидали несколько частей конфигурации, получили %d меток", len(labels))
	}
	for key, value := range labels {
		if len(key)+len(value) > 4096 {
			t.Fatalf("метка %s длиной %d байт превышает лимит containerd 4096", key, len(key)+len(value))
		}
	}
	parsed, ok := parseContainerConfig(labels)
	if !ok {
		t.Fatalf("части конфигурации не собрались обратно")
	}
	if len(parsed.Env) != len(env) || len(parsed.Labels) != len(imageLabels) || parsed.ImageRef != cfg.ImageRef {
		t.Fatalf("конфиг после сборки из частей отличается: env=%d labels=%d image=%q", len(parsed.Env), len(parsed.Labels), parsed.ImageRef)
	}
	// Лишняя старая часть за пределами счётчика не должна ломать разбор.
	labels["stead.config.999"] = "старый мусор"
	if _, ok := parseContainerConfig(labels); !ok {
		t.Fatalf("лишняя старая часть сломала разбор конфигурации")
	}
}

func TestContainerConfigLabelsUpdateAlwaysChunkedAndUTF8(t *testing.T) {
	cfg := ContainerConfig{
		ImageRef:  "nginx:alpine",
		Env:       []string{"TEXT=" + strings.Repeat("привет-мир-", 500)},
		Restart:   RestartPolicySpec{Name: "no"},
		LogConfig: LogConfigSpec{Type: "json-file"},
	}
	labels := containerConfigLabels(cfg, true)
	if labels[configChunkCountLabel] == "" {
		t.Fatalf("обновление конфигурации должно писать счётчик частей")
	}
	for key, value := range labels {
		if !utf8.ValidString(value) {
			t.Fatalf("часть %s разрезала символ UTF-8", key)
		}
		if len(key)+len(value) > 4096 {
			t.Fatalf("метка %s длиной %d байт превышает лимит containerd 4096", key, len(key)+len(value))
		}
	}
	parsed, ok := parseContainerConfig(labels)
	if !ok || len(parsed.Env) != 1 || parsed.Env[0] != cfg.Env[0] {
		t.Fatalf("конфиг с кириллицей не собрался обратно: ok=%v env=%v", ok, parsed.Env)
	}
}

func TestFormatPortBindingsKeepsProtocol(t *testing.T) {
	hostTCP, hostUDP := 8080, 5353
	ports := []PortSpec{
		{PrivatePort: 80, PublicPort: &hostTCP, Type: "tcp", HostIP: "127.0.0.1"},
		{PrivatePort: 53, PublicPort: &hostUDP, Type: "udp", HostIP: "127.0.0.1"},
	}
	bindings := formatPortBindings(ports)
	// Один и тот же номер порта в разных протоколах — разные ключи.
	if _, ok := bindings["80/tcp"]; !ok {
		t.Fatalf("нет ключа 80/tcp: %v", bindings)
	}
	entry, ok := bindings["53/udp"]
	if !ok {
		t.Fatalf("нет ключа 53/udp: %v", bindings)
	}
	list, ok := entry.([]map[string]string)
	if !ok || len(list) != 1 || list[0]["HostPort"] != "5353" {
		t.Fatalf("53/udp: %v", entry)
	}
	if _, ok := bindings["53/tcp"]; ok {
		t.Fatalf("UDP-порт попал в ключ tcp: %v", bindings)
	}
	// Объявленный без публикации UDP-порт остаётся ключом 53/udp без адреса.
	only := formatPortBindings([]PortSpec{{PrivatePort: 53, Type: "udp"}})
	if entry, ok := only["53/udp"]; !ok || entry != nil {
		t.Fatalf("expose 53/udp: %v", only)
	}
}
