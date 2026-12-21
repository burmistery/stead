package main

import (
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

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

func TestTerminalExecCommandPrefersBash(t *testing.T) {
	cases := []struct {
		name string
		tty  bool
		cmd  []string
		want []string
	}{
		{"пустая команда в TTY", true, nil, []string{"/bin/sh", "-c", "if command -v bash >/dev/null 2>&1; then exec bash -l; else exec sh; fi"}},
		{"дефолтный sh в TTY", true, []string{"/bin/sh"}, []string{"/bin/sh", "-c", "if command -v bash >/dev/null 2>&1; then exec bash -l; else exec sh; fi"}},
		{"короткое sh в TTY", true, []string{"sh"}, []string{"/bin/sh", "-c", "if command -v bash >/dev/null 2>&1; then exec bash -l; else exec sh; fi"}},
		{"явный bash не трогаем", true, []string{"/bin/bash"}, []string{"/bin/bash"}},
		{"явная команда не трогаем", true, []string{"/bin/sh", "-c", "echo hi"}, []string{"/bin/sh", "-c", "echo hi"}},
		{"без TTY остаётся sh", false, []string{"/bin/sh"}, []string{"/bin/sh"}},
		{"без TTY пустая — sh", false, nil, []string{"/bin/sh"}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := terminalExecCommand(tc.tty, tc.cmd)
			if len(got) != len(tc.want) {
				t.Fatalf("terminalExecCommand(%v, %v) = %q, ждали %q", tc.tty, tc.cmd, got, tc.want)
			}
			for i := range got {
				if got[i] != tc.want[i] {
					t.Fatalf("terminalExecCommand(%v, %v) = %q, ждали %q", tc.tty, tc.cmd, got, tc.want)
				}
			}
		})
	}
}

type countingExecWriter struct {
	header  http.Header
	body    []byte
	writes  int
	flushes int
}

func (w *countingExecWriter) Header() http.Header {
	if w.header == nil {
		w.header = make(http.Header)
	}
	return w.header
}
func (w *countingExecWriter) WriteHeader(int) {}
func (w *countingExecWriter) Write(p []byte) (int, error) {
	w.writes++
	w.body = append(w.body, p...)
	return len(p), nil
}
func (w *countingExecWriter) Flush() { w.flushes++ }

func TestStreamExecOutputCoalescesSmallChunks(t *testing.T) {
	a := &Agent{}
	sess := &execSession{Done: make(chan struct{})}
	chunks := make(chan []byte, 16)
	w := &countingExecWriter{}
	done := make(chan struct{})
	go func() {
		a.streamExecOutput(w, httptest.NewRequest(http.MethodPost, "/exec/1/start", nil), sess, chunks)
		close(done)
	}()
	// Эхо PTY приходит по несколько байтов; поток должен собрать их в один
	// Write по таймеру, а не отдавать по байту.
	for _, part := range []string{"r", "o", "o", "t", "@", "x", ":", "/", "#"} {
		chunks <- []byte(part)
	}
	time.Sleep(80 * time.Millisecond)
	if got := string(w.body); got != "root@x:/#" {
		t.Fatalf("вывод = %q, ждали %q", got, "root@x:/#")
	}
	if w.writes != 1 {
		t.Fatalf("записей %d, ждали одну коалесценцию", w.writes)
	}
	if w.flushes != 1 {
		t.Fatalf("Flush %d, ждали один", w.flushes)
	}
	close(sess.Done)
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("поток не завершился после Done")
	}
}
