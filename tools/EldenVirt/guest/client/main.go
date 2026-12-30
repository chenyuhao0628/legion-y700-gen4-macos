// SPDX-License-Identifier: BSD-2-Clause-Patent
// Standalone Darwin client. No Docker Desktop, daemon, context or global SSH changes.
package main

import (
	"errors"
	"fmt"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
)

func owned(path string, kind os.FileMode, private bool) bool {
	info, err := os.Lstat(path)
	if err != nil || info.Mode().Type() != kind || (private && info.Mode().Perm()&0077 != 0) {
		return false
	}
	st, ok := info.Sys().(*syscall.Stat_t)
	return ok && int(st.Uid) == os.Geteuid()
}

func endpoint(address string) (host, socket string, err error) {
	if filepath.IsAbs(address) {
		if !owned(address, os.ModeSocket, false) || !owned(filepath.Dir(address), os.ModeDir, true) {
			return "", "", errors.New("expected a Unix socket inside a private directory owned by this user")
		}
		return "elden-guest", address, nil
	}
	ip, err := netip.ParseAddr(address)
	if err != nil || !ip.Is4() || !ip.IsPrivate() {
		return "", "", errors.New("use the VMM socket or the guest's private IPv4 address")
	}
	return ip.String(), "", nil
}

func identity(env, fallback string) (string, error) {
	path := os.Getenv(env)
	if path == "" {
		path = fallback
	}
	path, err := filepath.Abs(path)
	// ssh expands percent tokens and environment substitutions in filenames.
	if err != nil || strings.ContainsAny(path, "%$\"\\\r\n") || !owned(path, 0, true) {
		return "", fmt.Errorf("%s must name a private regular file owned by this user", env)
	}
	return path, nil
}

func sshArgs(key, hosts, socket string, args []string) []string {
	opts := []string{"-F", "/dev/null", "-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes",
		"-o", "IdentityAgent=none", "-o", "ConnectTimeout=10", "-o", "StrictHostKeyChecking=yes",
		"-o", "GlobalKnownHostsFile=/dev/null", "-o", "HostKeyAlias=elden-guest",
		"-o", "UserKnownHostsFile=\"" + hosts + "\"", "-i", key}
	if socket != "" {
		// The socket path is passed as one quoted environment variable, never as shell source.
		opts = append(opts, "-o", "ProxyCommand=/usr/bin/nc -U \"$ELDEN_SOCKET\"")
	}
	return append(opts, args...)
}

func hostPull(dir, tmp, ref string) (string, error) {
	// Pass exactly one tagged image. A digest-only archive has no name for
	// the caller's next docker run. Keep this explicit command anonymous.
	if ref == "" || strings.HasPrefix(ref, "-") || strings.ContainsAny(ref, "@ \r\n\t") || strings.Contains(ref, "://") {
		return "", errors.New("host-pull expects one public image, e.g. hello-world:latest")
	}
	if !strings.Contains(filepath.Base(ref), ":") {
		ref += ":latest"
	}
	file := filepath.Join(tmp, "image.tar")
	pull := exec.Command(filepath.Join(dir, "crane"), "pull", "--platform=linux/arm64", "--format=tarball", "--", ref, file)
	pull.Env = append(os.Environ(), "DOCKER_CONFIG="+tmp, "HOME="+tmp)
	pull.Stdout, pull.Stderr = os.Stdout, os.Stderr
	if err := pull.Run(); err != nil {
		return "", err
	}
	return file, nil
}

func forwardSpec(spec string) (string, error) {
	parts := strings.Split(spec, ":")
	bad := errors.New("forward expects LOCAL_PORT:GUEST_PORT, both between 1 and 65535")
	if len(parts) != 2 {
		return "", bad
	}
	for _, part := range parts {
		port, err := strconv.ParseUint(part, 10, 16)
		if err != nil || port == 0 || strconv.FormatUint(port, 10) != part {
			return "", bad
		}
	}
	return "127.0.0.1:" + parts[0] + ":127.0.0.1:" + parts[1], nil
}

func run(args []string) error {
	if len(args) < 3 {
		return errors.New("usage: elden-docker ENDPOINT version|run ...|host-pull IMAGE|forward LOCAL:GUEST|elden-poweroff")
	}
	host, socket, err := endpoint(args[1])
	if err != nil {
		return err
	}
	self, err := os.Executable()
	if err != nil {
		return err
	}
	dir := filepath.Dir(self)
	key, err := identity("ELDEN_KEY", filepath.Join(dir, "id_ed25519"))
	if err != nil {
		return err
	}
	hosts, err := identity("ELDEN_HOSTS", filepath.Join(dir, "known_hosts"))
	if err != nil {
		return err
	}
	for _, k := range []string{"DOCKER_CONTEXT", "DOCKER_HOST", "DOCKER_TLS_VERIFY", "DOCKER_TLS", "DOCKER_CERT_PATH"} {
		os.Unsetenv(k)
	}
	os.Setenv("ELDEN_SOCKET", socket)
	os.Setenv("ELDEN_KEY", key)
	os.Setenv("ELDEN_HOSTS", hosts)
	if args[2] == "forward" {
		if len(args) != 4 || socket == "" {
			return errors.New("forward requires the private vsock socket and LOCAL_PORT:GUEST_PORT")
		}
		spec, err := forwardSpec(args[3])
		if err != nil {
			return err
		}
		opts := sshArgs(key, hosts, socket, []string{"-N", "-T", "-o", "ExitOnForwardFailure=yes",
			"-o", "ServerAliveInterval=15", "-L", spec, "root@" + host})
		// Stay in the foreground. Closing this process closes the only listener.
		return syscall.Exec("/usr/bin/ssh", append([]string{"/usr/bin/ssh"}, opts...), os.Environ())
	}
	// The supplied CLI looks up ssh in PATH. Scope the helper to this process tree only.
	tmp, err := os.MkdirTemp("", "elden-docker-")
	if err != nil {
		return err
	}
	defer os.Remove(tmp)
	if args[2] == "host-pull" {
		if len(args) != 4 {
			return errors.New("host-pull expects a single image reference")
		}
		defer os.Remove(filepath.Join(tmp, "image.tar"))
		file, err := hostPull(dir, tmp, args[3])
		if err != nil {
			return err
		}
		args = []string{args[0], args[1], "load", "-i", file}
	}
	if strings.Contains(tmp, ":") {
		return errors.New("temporary directory contains a PATH separator")
	}
	link := filepath.Join(tmp, "ssh")
	if err := os.Symlink(self, link); err != nil {
		return err
	}
	defer os.Remove(link)
	os.Setenv("PATH", tmp+":"+os.Getenv("PATH"))
	var cmd *exec.Cmd
	if len(args) == 3 && args[2] == "elden-poweroff" {
		cmd = exec.Command("/usr/bin/ssh", sshArgs(key, hosts, socket, []string{"root@" + host, args[2]})...)
	} else {
		cmd = exec.Command(filepath.Join(dir, "docker"), append([]string{"--host", "ssh://root@" + host}, args[2:]...)...)
	}
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	return cmd.Run()
}

func main() {
	var err error
	if filepath.Base(os.Args[0]) == "ssh" {
		opts := sshArgs(os.Getenv("ELDEN_KEY"), os.Getenv("ELDEN_HOSTS"), os.Getenv("ELDEN_SOCKET"), os.Args[1:])
		err = syscall.Exec("/usr/bin/ssh", append([]string{"/usr/bin/ssh"}, opts...), os.Environ())
	} else {
		err = run(os.Args)
	}
	if err != nil {
		var exit *exec.ExitError
		if errors.As(err, &exit) && exit.ExitCode() >= 0 {
			os.Exit(exit.ExitCode())
		}
		fmt.Fprintln(os.Stderr, "elden-docker:", err)
		os.Exit(1)
	}
}
