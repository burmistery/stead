package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	specs "github.com/opencontainers/runtime-spec/specs-go"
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
	if m.Type != "volume" || m.Target != "/var/opt/memos" || m.ReadOnly || m.Name != "memos-b1f11511" {
		t.Fatalf("неверное монтирование: %+v", m)
	}
	root := filepath.Join(volumesDir, "memos-b1f11511")
	if info, err := os.Stat(root); err != nil || !info.IsDir() {
		t.Fatalf("каталог тома %s не создан: %v", root, err)
	}
	names, err := listVolumeNames()
	if err != nil {
		t.Fatalf("listVolumeNames: %v", err)
	}
	if len(names) != 1 || names[0] != "memos-b1f11511" {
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
	if len(again) != 1 || again[0].Name != "memos-b1f11511" {
		t.Fatalf("ожидали тот же том memos-b1f11511, получили %+v", again)
	}
	if data, err := os.ReadFile(marker); err != nil || string(data) != "data" {
		t.Fatalf("данные тома потеряны при повторном подключении: %v", err)
	}
}

func TestImageVolumeNamesForMultiplePaths(t *testing.T) {
	names := imageVolumeNames("registry.example/team/app:1", []string{"/cache", "/data"})
	if len(names) != 2 || names[0] != "app-bf2101a2" || names[1] != "app-a32fd31a" {
		t.Fatalf("imageVolumeNames = %v", names)
	}
	for _, name := range names {
		if !strings.HasPrefix(name, "app-") || len(name) != len("app-")+8 {
			t.Fatalf("имя тома не в формате <образ>-XXXXXXXX: %q", name)
		}
		for _, r := range strings.TrimPrefix(name, "app-") {
			if !((r >= '0' && r <= '9') || (r >= 'a' && r <= 'f')) {
				t.Fatalf("хеш имени тома не lowercase hex: %q", name)
			}
		}
	}
	again := imageVolumeNames("registry.example/team/app:1", []string{"/cache", "/data"})
	if strings.Join(names, ",") != strings.Join(again, ",") {
		t.Fatalf("имена должны быть детерминированными: %v vs %v", names, again)
	}
	// Короткая ссылка и ссылка с latest — один и тот же канонический образ.
	short := imageVolumeNames("neosmemo/memos", []string{"/var/opt/memos"})
	latest := imageVolumeNames("neosmemo/memos:latest", []string{"/var/opt/memos"})
	if short[0] != latest[0] {
		t.Fatalf("один образ с разной записью дал разные имена: %v vs %v", short, latest)
	}
	if short[0] == names[0] {
		t.Fatalf("разные образы дали одинаковое имя тома: %v", short)
	}
	differentPath := imageVolumeNames("neosmemo/memos", []string{"/other"})
	if differentPath[0] == short[0] {
		t.Fatalf("разные пути дали одинаковое имя тома: %v", differentPath)
	}
}

func TestLegacyImageVolumeIsMigratedWithData(t *testing.T) {
	saved := volumesDir
	volumesDir = filepath.Join(t.TempDir(), "volumes")
	t.Cleanup(func() { volumesDir = saved })

	declared := []string{"/var/opt/memos"}
	legacyNames := legacyImageVolumeNames("neosmemo/memos:stable", declared)
	if len(legacyNames) != 1 || legacyNames[0] != "memos" {
		t.Fatalf("старое имя = %v", legacyNames)
	}
	legacyRoot := filepath.Join(volumesDir, legacyNames[0])
	if err := os.MkdirAll(legacyRoot, 0o755); err != nil {
		t.Fatal(err)
	}
	marker := filepath.Join(legacyRoot, "memos.db")
	if err := os.WriteFile(marker, []byte("legacy-data"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(volumeMetaDir(), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := writeVolumeMeta(volumeMeta{Name: "memos", Labels: map[string]string{"stead.name": "Мои данные"}}); err != nil {
		t.Fatal(err)
	}

	mounts, err := addImageVolumeMounts("neosmemo/memos:stable", []string{"/var/opt/memos"}, nil)
	if err != nil {
		t.Fatalf("addImageVolumeMounts: %v", err)
	}
	newName := imageVolumeName("neosmemo/memos:stable", "/var/opt/memos")
	if len(mounts) != 1 || mounts[0].Name != newName {
		t.Fatalf("ожидали новый том %s, получили %+v", newName, mounts)
	}
	if _, err := os.Stat(legacyRoot); !os.IsNotExist(err) {
		t.Fatalf("старый каталог тома остался: %v", err)
	}
	data, err := os.ReadFile(filepath.Join(volumesDir, newName, "memos.db"))
	if err != nil || string(data) != "legacy-data" {
		t.Fatalf("данные переименованного тома потеряны: %q, %v", data, err)
	}
	if meta := readVolumeMeta(newName); meta.Name != newName || meta.Labels["stead.name"] != "Мои данные" {
		t.Fatalf("метаданные тома не перенесены: %+v", meta)
	}
	if _, err := os.Stat(filepath.Join(volumeMetaDir(), "memos.json")); !os.IsNotExist(err) {
		t.Fatalf("старый файл метаданных остался: %v", err)
	}
}

func TestLegacyImageVolumeMultipleTargetsMigrated(t *testing.T) {
	saved := volumesDir
	volumesDir = filepath.Join(t.TempDir(), "volumes")
	t.Cleanup(func() { volumesDir = saved })
	declared := []string{"/cache", "/data"}
	legacy := legacyImageVolumeNames("registry.example/team/app:1", declared)
	for i, name := range legacy {
		root := filepath.Join(volumesDir, name)
		if err := os.MkdirAll(root, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(root, "marker"), []byte(declared[i]), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	mounts, err := addImageVolumeMounts("registry.example/team/app:1", declared, nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(mounts) != 2 {
		t.Fatalf("ожидали два тома, получили %+v", mounts)
	}
	want := imageVolumeNames("registry.example/team/app:1", declared)
	for i, mount := range mounts {
		if mount.Target != declared[i] || mount.Name != want[i] {
			t.Fatalf("том %d = %+v, ожидали имя %s", i, mount, want[i])
		}
		data, err := os.ReadFile(filepath.Join(volumesDir, mount.Name, "marker"))
		if err != nil || string(data) != declared[i] {
			t.Fatalf("данные тома %s потеряны: %q, %v", mount.Name, data, err)
		}
	}
}

func TestSortedImageVolumes(t *testing.T) {
	got := sortedImageVolumes(map[string]struct{}{"/b": {}, "/a": {}, "  ": {}})
	if len(got) != 2 || got[0] != "/a" || got[1] != "/b" {
		t.Fatalf("sortedImageVolumes = %v", got)
	}
}

func TestLiteralImagePrefixVolumeIsMigrated(t *testing.T) {
	saved := volumesDir
	volumesDir = filepath.Join(t.TempDir(), "volumes")
	t.Cleanup(func() { volumesDir = saved })

	imageRef := "neosmemo/memos:stable"
	target := "/var/opt/memos"
	literal := literalImageVolumeName(imageRef, target)
	if literal != "image-b1f11511" {
		t.Fatalf("literalImageVolumeName = %q", literal)
	}
	legacyRoot := filepath.Join(volumesDir, literal)
	if err := os.MkdirAll(legacyRoot, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(legacyRoot, "memos.db"), []byte("data"), 0o644); err != nil {
		t.Fatal(err)
	}
	mounts, err := addImageVolumeMounts(imageRef, []string{target}, nil)
	if err != nil {
		t.Fatalf("addImageVolumeMounts: %v", err)
	}
	want := "memos-b1f11511"
	if len(mounts) != 1 || mounts[0].Name != want {
		t.Fatalf("ожидали том %s, получили %+v", want, mounts)
	}
	data, err := os.ReadFile(filepath.Join(volumesDir, want, "memos.db"))
	if err != nil || string(data) != "data" {
		t.Fatalf("данные тома потеряны: %q, %v", data, err)
	}
	if _, err := os.Stat(legacyRoot); !os.IsNotExist(err) {
		t.Fatalf("старый каталог остался: %v", err)
	}
}

func TestRefreshMountSourcesRewritesVolumeBind(t *testing.T) {
	saved := volumesDir
	volumesDir = "/var/lib/stead/volumes"
	t.Cleanup(func() { volumesDir = saved })

	spec := &specs.Spec{Mounts: []specs.Mount{
		{Type: "bind", Source: "/var/lib/stead/volumes/memos", Destination: "/var/opt/memos", Options: []string{"rbind", "rw"}},
		{Type: "bind", Source: "/etc/hosts", Destination: "/etc/hosts"},
		{Type: "tmpfs", Source: "tmpfs", Destination: "/tmp"},
	}}
	mounts := []MountSpec{{Type: "volume", Name: "memos-b1f11511", Target: "/var/opt/memos"}}
	if !refreshMountSources(spec, mounts) {
		t.Fatal("ожидали изменение spec")
	}
	if spec.Mounts[0].Source != "/var/lib/stead/volumes/memos-b1f11511" {
		t.Fatalf("источник тома не обновлён: %q", spec.Mounts[0].Source)
	}
	if spec.Mounts[1].Source != "/etc/hosts" || spec.Mounts[2].Type != "tmpfs" {
		t.Fatalf("посторонние монтирования изменены: %+v", spec.Mounts)
	}
	if refreshMountSources(spec, mounts) {
		t.Fatal("повторный вызов не должен менять spec")
	}
}
