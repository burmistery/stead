package main

import (
	"encoding/hex"
	"os"
	"path/filepath"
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

func TestAddImageVolumeMountsCreatesAnonymousVolume(t *testing.T) {
	saved := volumesDir
	volumesDir = filepath.Join(t.TempDir(), "volumes")
	t.Cleanup(func() { volumesDir = saved })

	mounts, err := addImageVolumeMounts([]string{"/var/opt/memos"}, nil)
	if err != nil {
		t.Fatalf("addImageVolumeMounts: %v", err)
	}
	if len(mounts) != 1 {
		t.Fatalf("ожидали один том, получили %+v", mounts)
	}
	m := mounts[0]
	if m.Type != "volume" || m.Target != "/var/opt/memos" || m.ReadOnly {
		t.Fatalf("неверное монтирование: %+v", m)
	}
	if len(m.Name) != 64 {
		t.Fatalf("имя анонимного тома должно быть 64 hex, получили %q (%d)", m.Name, len(m.Name))
	}
	if _, err := hex.DecodeString(m.Name); err != nil {
		t.Fatalf("имя тома не hex: %v", err)
	}
	root := filepath.Join(volumesDir, m.Name)
	if info, err := os.Stat(root); err != nil || !info.IsDir() {
		t.Fatalf("каталог тома %s не создан: %v", root, err)
	}

	names, err := listVolumeNames()
	if err != nil {
		t.Fatalf("listVolumeNames: %v", err)
	}
	if len(names) != 1 || names[0] != m.Name {
		t.Fatalf("том не виден в списке томов: %v", names)
	}

	// Повторный вызов для уже смонтированного пути не создаёт новый том.
	again, err := addImageVolumeMounts([]string{"/var/opt/memos"}, mounts)
	if err != nil {
		t.Fatalf("повторный addImageVolumeMounts: %v", err)
	}
	if len(again) != 1 || again[0].Name != m.Name {
		t.Fatalf("ожидали то же монтирование, получили %+v", again)
	}
}

func TestSortedImageVolumes(t *testing.T) {
	got := sortedImageVolumes(map[string]struct{}{"/b": {}, "/a": {}, "  ": {}})
	if len(got) != 2 || got[0] != "/a" || got[1] != "/b" {
		t.Fatalf("sortedImageVolumes = %v", got)
	}
}
