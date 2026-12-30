// SPDX-License-Identifier: BSD-2-Clause-Patent
package main

import (
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestEndpoint(t *testing.T) {
	for _, addr := range [][4]byte{{10, 0, 0, 1}, {172, 16, 0, 1}, {192, 168, 0, 1}} {
		ip := netip.AddrFrom4(addr).String()
		if host, socket, err := endpoint(ip); err != nil || host != ip || socket != "" {
			t.Error("expected private IPv4 address")
		}
	}
	for _, address := range []string{"::1", "localhost", "user@host", "127.0.0.1", "203.0.113.1", "169.254.0.1"} {
		if _, _, err := endpoint(address); err == nil {
			t.Error("unexpected endpoint")
		}
	}
	dir, err := os.MkdirTemp("/tmp", "elden-test-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.Remove(dir)
	path := filepath.Join(dir, "ssh.sock")
	listener, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	if host, socket, err := endpoint(path); err != nil || host != "elden-guest" || socket != path {
		t.Error("expected owned socket")
	}
	if err := os.Chmod(dir, 0750); err != nil {
		t.Fatal(err)
	}
	if _, _, err := endpoint(path); err == nil {
		t.Error("accepted non-private socket directory")
	}
}

func TestCredentials(t *testing.T) {
	name := filepath.Join(t.TempDir(), "a key")
	t.Setenv("ELDEN_KEY", name)
	if err := os.WriteFile(name, []byte("fixture"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := identity("ELDEN_KEY", ""); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(name, 0644); err != nil {
		t.Fatal(err)
	}
	if _, err := identity("ELDEN_KEY", ""); err == nil {
		t.Error("accepted shared identity")
	}
	options := strings.Join(sshArgs("identity", "known hosts", "ignored socket", nil), " ")
	if !strings.Contains(options, "StrictHostKeyChecking=yes") || strings.Contains(options, "ignored socket") {
		t.Error("host key validation or proxy argument handling changed")
	}
}

func TestHostPull(t *testing.T) {
	dir := t.TempDir()
	stub := "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$6\"\n"
	if err := os.WriteFile(filepath.Join(dir, "crane"), []byte(stub), 0700); err != nil {
		t.Fatal(err)
	}
	for _, bad := range []string{"", "-v", "--insecure", "one two", "img@sha256:fake", "http://registry/name"} {
		if _, err := hostPull(dir, dir, bad); err == nil {
			t.Error("unexpected host-pull argument")
		}
	}
	for _, ref := range []string{"hello-world", "hello-world:latest"} {
		file, err := hostPull(dir, dir, ref)
		if err != nil {
			t.Fatal(err)
		}
		raw, err := os.ReadFile(file)
		if err != nil || string(raw) != "pull\n--platform=linux/arm64\n--format=tarball\n--\nhello-world:latest\n"+file+"\n" {
			t.Error("wrong native platform, tag or output")
		}
	}
}

func TestLoopbackOnly(t *testing.T) {
	if got, err := forwardSpec("8080:80"); err != nil || got != "127.0.0.1:8080:127.0.0.1:80" {
		t.Error("expected loopback-only SSH listener")
	}
	for _, bad := range []string{"-1:1", "0:80", "80:0", "8080:65536", "a:8", "host:7:7", "7:host:7", "80:22\n"} {
		if _, err := forwardSpec(bad); err == nil {
			t.Error("accepted a non-numeric or out-of-range port")
		}
	}
}
