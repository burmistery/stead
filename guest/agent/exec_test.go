package main

import (
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	specs "github.com/opencontainers/runtime-spec/specs-go"
)

func TestExecCwdFallbacks(t *testing.T) {
	base := &specs.Spec{Process: &specs.Process{Cwd: "/"}}
	cases := []struct {
		name      string
		requested string
		container string
		spec      *specs.Spec
		want      string
	}{
		{"явный из запроса", "/app", "/srv", base, "/app"},
		{"рабочий каталог контейнера", "", "/srv", base, "/srv"},
		{"из OCI-спеки, когда у образа пустой WorkingDir", "", "", base, "/"},
		{"нет спеки — корень", "", "", nil, "/"},
		{"пустой Cwd в спеке — корень", "", "", &specs.Spec{Process: &specs.Process{}}, "/"},
		{"пробелы считаются пустым", "  ", "  ", base, "/"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := execCwd(tc.requested, tc.container, tc.spec); got != tc.want {
				t.Fatalf("execCwd(%q, %q) = %q, ждали %q", tc.requested, tc.container, got, tc.want)
			}
		})
	}
}

func TestBaseCapabilitiesCopied(t *testing.T) {
	src := &specs.LinuxCapabilities{
		Bounding:  []string{"CAP_CHOWN", "CAP_NET_BIND_SERVICE"},
		Effective: []string{"CAP_CHOWN"},
		Permitted: []string{"CAP_CHOWN"},
	}
	got := baseCapabilities(&specs.Spec{Process: &specs.Process{Capabilities: src}})
	if got == nil || len(got.Bounding) != 2 || got.Bounding[0] != "CAP_CHOWN" {
		t.Fatalf("capabilities не скопированы: %+v", got)
	}
	got.Bounding[0] = "CAP_KILL"
	if src.Bounding[0] != "CAP_CHOWN" {
		t.Fatal("capabilities должны копироваться, а не разделять слайс")
	}
	if baseCapabilities(nil) != nil || baseCapabilities(&specs.Spec{Process: &specs.Process{}}) != nil {
		t.Fatal("без capabilities ожидали nil")
	}
}

func TestExecInputWritesToStdinPipe(t *testing.T) {
	pr, pw := io.Pipe()
	defer pw.Close()
	sess := &execSession{ID: "exec-test", StdinR: pr, StdinW: pw}
	a := &Agent{execs: map[string]*execSession{sess.ID: sess}}

	req := httptest.NewRequest(http.MethodPost, "/exec/exec-test/input", strings.NewReader("ls\n"))
	rec := httptest.NewRecorder()
	got := make(chan string, 1)
	go func() {
		buf := make([]byte, len("ls\n"))
		if _, err := io.ReadFull(pr, buf); err == nil {
			got <- string(buf)
		}
	}()
	a.handleExecInput(rec, req, sess.ID)
	if rec.Code != http.StatusNoContent {
		t.Fatalf("код ответа %d, ждали 204: %s", rec.Code, rec.Body.String())
	}
	if text := <-got; text != "ls\n" {
		t.Fatalf("в stdin попало %q, ждали %q", text, "ls\n")
	}
}
