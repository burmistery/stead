package main

import (
	"fmt"
	"net/http"
	"syscall"
)

// apiFilesystemUsage — занятое/свободное место ext4-диска изнутри гостя.
// Те же поля, что у DiskSpaceInfo на хосте, чтобы UI не пересчитывал байты.
type apiFilesystemUsage struct {
	CapacityBytes int64 `json:"capacityBytes"`
	UsedBytes     int64 `json:"usedBytes"`
	FreeBytes     int64 `json:"freeBytes"`
}

// Каталоги, на которых смонтированы data.img и images.img. В тестах
// подменяются временными каталогами.
var (
	guestDiskDataDir   = configGuestStateDir
	guestDiskImagesDir = configGuestContainerdDir
)

func filesystemUsage(path string) (apiFilesystemUsage, error) {
	var stats syscall.Statfs_t
	if err := syscall.Statfs(path, &stats); err != nil {
		return apiFilesystemUsage{}, fmt.Errorf("statfs %s: %w", path, err)
	}
	blockSize := int64(stats.Bsize)
	capacity := int64(stats.Blocks) * blockSize
	free := int64(stats.Bfree) * blockSize
	if free < 0 {
		free = 0
	}
	if free > capacity {
		free = capacity
	}
	return apiFilesystemUsage{
		CapacityBytes: capacity,
		UsedBytes:     capacity - free,
		FreeBytes:     free,
	}, nil
}

func diskSpaceForPaths(dataPath, imagesPath string) (map[string]any, error) {
	data, err := filesystemUsage(dataPath)
	if err != nil {
		return nil, fmt.Errorf("диск данных: %w", err)
	}
	images, err := filesystemUsage(imagesPath)
	if err != nil {
		return nil, fmt.Errorf("диск образов: %w", err)
	}
	return map[string]any{"data": data, "images": images}, nil
}

// handleDiskSpace — `GET /_stead/diskspace`: статистика дисков, пока ВМ
// запущена (на хосте образы смонтированы гостем и напрямую недоступны).
func (a *Agent) handleDiskSpace(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		dockerError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	payload, err := diskSpaceForPaths(guestDiskDataDir, guestDiskImagesDir)
	if err != nil {
		dockerError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, payload)
}
