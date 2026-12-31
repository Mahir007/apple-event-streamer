package player

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

// For local playlists, lavf only allows file, crypto and data by default,
// which blocks the https URLs inside them.
const ProtocolWhitelist = `--demuxer-lavf-o=protocol_whitelist="file,crypto,data,https,http,tls,tcp"`

// lavf's HLS demuxer ignores subtitle renditions ("Can't support the
// subtitle") unless strict compliance is relaxed.
const experimentalSubs = ",strict=experimental"

type Kind int

const (
	MPV Kind = iota
	MPVNet
	MPVApp // the mpv app on Android, which runs apart from this terminal
)

func (k Kind) String() string {
	switch k {
	case MPVNet:
		return "mpvnet"
	case MPVApp:
		return "mpv app"
	}
	return "mpv"
}

// For MPVApp, Path is am, which starts the app.
type Player struct {
	Kind Kind
	Path string
}

// A variable so that tests can act as Android on other systems.
var android = runtime.GOOS == "android"

func Find(mpvPath, mpvnetPath string) (*Player, error) {
	windows := runtime.GOOS == "windows"
	switch {
	case mpvnetPath != "" && (mpvPath == "" || windows):
		return explicit(MPVNet, mpvnetPath)
	case mpvPath != "":
		return explicit(MPV, mpvPath)
	}

	if android {
		return &Player{Kind: MPVApp, Path: "am"}, nil
	}
	if windows {
		if p := lookup("mpvnet", mpvnetLocations()); p != "" {
			return &Player{Kind: MPVNet, Path: p}, nil
		}
	}
	if p := lookup("mpv", mpvLocations()); p != "" {
		return &Player{Kind: MPV, Path: p}, nil
	}
	if windows {
		return nil, errors.New("neither mpvnet nor mpv was found on PATH; install one or pass --mpvnet/--mpv")
	}
	return nil, errors.New("mpv was not found on PATH; install it or pass --mpv")
}

func explicit(k Kind, p string) (*Player, error) {
	resolved, err := exec.LookPath(p)
	if err != nil {
		return nil, fmt.Errorf("--%s %s: %w", k, p, err)
	}
	return &Player{Kind: k, Path: resolved}, nil
}

func lookup(name string, extra []string) string {
	if p, err := exec.LookPath(name); err == nil {
		return p
	}
	for _, p := range extra {
		if st, err := os.Stat(p); err == nil && !st.IsDir() {
			return p
		}
	}
	return ""
}

func mpvnetLocations() []string {
	var out []string
	for _, env := range []string{"LOCALAPPDATA", "ProgramFiles", "ProgramFiles(x86)"} {
		if dir := os.Getenv(env); dir != "" {
			sub := "mpv.net"
			if env == "LOCALAPPDATA" {
				sub = filepath.Join("Programs", "mpv.net")
			}
			out = append(out, filepath.Join(dir, sub, "mpvnet.exe"))
		}
	}
	return out
}

func mpvLocations() []string {
	switch runtime.GOOS {
	case "darwin":
		out := []string{"/Applications/mpv.app/Contents/MacOS/mpv", "/opt/homebrew/bin/mpv", "/usr/local/bin/mpv"}
		if home, err := os.UserHomeDir(); err == nil {
			out = append(out, filepath.Join(home, "Applications/mpv.app/Contents/MacOS/mpv"))
		}
		return out
	case "windows":
		var out []string
		if dir := os.Getenv("ProgramFiles"); dir != "" {
			out = append(out, filepath.Join(dir, "mpv", "mpv.exe"))
		}
		if dir := os.Getenv("LOCALAPPDATA"); dir != "" {
			out = append(out, filepath.Join(dir, "Microsoft", "WinGet", "Links", "mpv.exe"))
		}
		return out
	}
	return []string{"/usr/local/bin/mpv", "/snap/bin/mpv"}
}

type Options struct {
	Title     string
	Subtitles bool
	SubLangs  []string
	Extra     []string
}

func (p *Player) Args(playlist string, o Options) []string {
	lavf := ProtocolWhitelist
	if o.Subtitles {
		lavf += experimentalSubs
	}
	args := []string{lavf}
	if p.Kind == MPVNet {
		// mpv.net defaults to a single instance: a second launch forwards
		// its files and exits at once, which would end our wait (and delete
		// the playlist) while playback continues elsewhere.
		args = append(args, "--process-instance=multi")
	}
	if o.Title != "" {
		args = append(args, "--force-media-title="+o.Title)
	}
	if len(o.SubLangs) > 0 {
		args = append(args, "--slang="+strings.Join(o.SubLangs, ","))
	}
	args = append(args, o.Extra...)
	return append(args, playlist)
}

var systemShell = "/system/bin/sh"

// Termux from Google Play can't run its own programs directly, only with its
// LD_PRELOAD library termux-exec, which the system shell loads and Go's execve
// bypasses.
func command(path string, args ...string) *exec.Cmd {
	if android {
		return exec.Command(systemShell, append([]string{"-c", `exec "$0" "$@"`, path}, args...)...)
	}
	return exec.Command(path, args...)
}

// Interrupts are left to the player, which shares the terminal and gets Ctrl+C
// itself. If it hasn't exited a few seconds after one, it's killed, which
// covers GUI players such as mpv.net.
func (p *Player) Run(args []string, cleanup func()) (int, error) {
	defer cleanup()
	cmd := command(p.Path, args...)
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr

	sigs := make(chan os.Signal, 1)
	signal.Notify(sigs, interruptSignals...)
	defer signal.Stop(sigs)

	if err := cmd.Start(); err != nil {
		return 1, fmt.Errorf("starting %s: %w", p.Kind, err)
	}

	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()

	var err error
	var kill <-chan time.Time
wait:
	for {
		select {
		case err = <-done:
			break wait
		case <-sigs:
			if kill == nil {
				kill = time.After(3 * time.Second)
			}
		case <-kill:
			cmd.Process.Kill()
		}
	}

	var exitErr *exec.ExitError
	switch {
	case err == nil:
		return 0, nil
	case errors.As(err, &exitErr):
		if code := exitErr.ExitCode(); code >= 0 {
			return code, nil
		}
		return 130, nil // killed by a signal
	}
	return 1, err
}
