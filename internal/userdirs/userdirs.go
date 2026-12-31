package userdirs

import (
	"bufio"
	"bytes"
	"errors"
	"fmt"
	"os"
	pathpkg "path"
	"path/filepath"
	"strings"
)

// Not always ~/Downloads: Windows lets the user move it, and Linux desktops
// often translate it (~/Téléchargements). It may not exist yet.
func Downloads() (string, error) {
	dir, err := downloads()
	if err != nil {
		return "", err
	}
	if !filepath.IsAbs(dir) {
		return "", errors.New("couldn't find your Downloads folder")
	}
	return filepath.Clean(dir), nil
}

// termux-setup-storage makes this link to the device's Downloads folder. Until
// it has run, the folder has to stay missing: a real folder there would hold
// files no other app can see.
func termuxDownloads(home string) (string, error) {
	dir := filepath.Join(home, "storage", "downloads")
	if _, err := os.Stat(dir); err != nil {
		return "", fmt.Errorf("%s isn't available, run termux-setup-storage", dir)
	}
	return dir, nil
}

// Only the documented form counts: a double-quoted "$HOME/..." or absolute
// path, where $HOME itself means disabled. XDG paths are Unix paths, hence
// package path.
func xdgDownloadDir(config []byte, home string) string {
	sc := bufio.NewScanner(bytes.NewReader(config))
	for sc.Scan() {
		v, ok := strings.CutPrefix(strings.TrimSpace(sc.Text()), "XDG_DOWNLOAD_DIR=")
		if !ok || len(v) < 2 || v[0] != '"' || v[len(v)-1] != '"' {
			continue
		}
		var b strings.Builder // unquote: \x is x
		for i := 1; i < len(v)-1; i++ {
			if v[i] == '\\' && i+1 < len(v)-1 {
				i++
			}
			b.WriteByte(v[i])
		}
		path := b.String()
		if rest, ok := strings.CutPrefix(path, "$HOME"); ok && (rest == "" || rest[0] == '/') {
			path = home + rest
		}
		if !pathpkg.IsAbs(path) || pathpkg.Clean(path) == pathpkg.Clean(home) {
			return ""
		}
		return path
	}
	return ""
}
