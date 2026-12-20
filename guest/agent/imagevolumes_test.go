package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestMissingImageVolumeTargetsSkipsExplicitMounts(t *testing.T) {
	declared := []string{"/var/opt/memos", "/data/", "/data"}
	mounts := []MountSpec{{Type: "volume", Name: "memos", Target: "/var/opt/memos"}}

	got, err := missingImageVolumeTargets(declared, mounts)
	if err != nil {
		t.Fatalf("missingImageVolumeTargets: %v", err)
	}
	if len(got) != 1 || got[0] != "/data" {
		t.Fatalf("ожидали только /data, получили %v", got)
	}
}

func TestMissingImageVolumeTargetsRejectsServicePath(t *testing.T) {
	if _, err := missingImageVolumeTargets([]string{"/etc/hosts"}, nil); err == nil {
		t.Fatal("ожидали ошибку для служебного пути /etc/hosts")
	}
}

func TestImageVolumeBaseName(t *testing.T) {
	cases := map[string]string{
		"neosmemo/memos:stable":           "memos",
		"neosmemo/memos":                  "memos",
		"ghcr.io/Some/App@sha256:abcdef":  "app",
		"localhost:5000/ns/my_app.v1:tag": "my_app.v1",
		"":                                "volume",
		"repo/---":                        "volume",
	}
	for ref, want := range cases {
		if got := imageVolumeBaseName(ref); got != want {
			t.Errorf("imageVolumeBaseName(%q) = %q, ожидали %q", ref, got, want)
		}
	}
}

func TestAddImageVolumeMountsUsesImageNameAndReusesVolume(t *testing.T) {
	saved := volumesDir
	volumesDir = filepath.Join(t.TempDir(), "volumes")
	t.Cleanup(func() { volumesDir = saved })

	mounts, err := addImageVolumeMounts("neosmemo/memos:stable", []string{"/var/opt/memos"}, nil)
	if err != nil {
		t.Fatalf("addImageVolumeMounts: %v", err)
	}
	if len(mounts) != 1 {
		t.Fatalf("ожидали один том, получили %+v", mounts)
	}
	m := mounts[0]
	if m.Type != "volume" || m.Target != "/var/opt/memos" || m.ReadOnly || m.Name != "memos" {
		t.Fatalf("неверное монтирование: %+v", m)
	}
	root := filepath.Join(volumesDir, "memos")
	if info, err := os.Stat(root); err != nil || !info.IsDir() {
		t.Fatalf("каталог тома %s не создан: %v", root, err)
	}
	names, err := listVolumeNames()
	if err != nil {
		t.Fatalf("listVolumeNames: %v", err)
	}
	if len(names) != 1 || names[0] != "memos" {
		t.Fatalf("том не виден в списке томов: %v", names)
	}
	// Данные тома сохраняются при повторном подключении к новому контейнеру.
	marker := filepath.Join(root, "memos.db")
	if err := os.WriteFile(marker, []byte("data"), 0o644); err != nil {
		t.Fatal(err)
	}
	again, err := addImageVolumeMounts("neosmemo/memos:stable", []string{"/var/opt/memos"}, nil)
	if err != nil {
		t.Fatalf("повторный addImageVolumeMounts: %v", err)
	}
	if len(again) != 1 || again[0].Name != "memos" {
		t.Fatalf("ожидали тот же том memos, получили %+v", again)
	}
	if data, err := os.ReadFile(marker); err != nil || string(data) != "data" {
		t.Fatalf("данные тома потеряны при повторном подключении: %v", err)
	}
}

func TestImageVolumeNamesForMultiplePaths(t *testing.T) {
	names := imageVolumeNames("registry.example/team/app:1", []string{"/cache", "/data"})
	if len(names) != 2 || names[0] != "app" || !strings.HasPrefix(names[1], "app-") || names[1] == "app" {
		t.Fatalf("imageVolumeNames = %v", names)
	}
	again := imageVolumeNames("registry.example/team/app:1", []string{"/cache", "/data"})
	if names[1] != again[1] {
		t.Fatalf("имена должны быть детерминированными: %v vs %v", names, again)
	}
}

func TestSortedImageVolumes(t *testing.T) {
	got := sortedImageVolumes(map[string]struct{}{"/b": {}, "/a": {}, "  ": {}})
	if len(got) != 2 || got[0] != "/a" || got[1] != "/b" {
		t.Fatalf("sortedImageVolumes = %v", got)
	}
}
