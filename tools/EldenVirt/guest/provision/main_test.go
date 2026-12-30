// SPDX-License-Identifier: BSD-2-Clause-Patent
package main

import (
	"bytes"
	"compress/gzip"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

// Opt in on an Apple silicon development Mac with a verified, hydrated release.
// Never initialize the input bundle or use a real account's client identity.
func TestFactoryBoot(t *testing.T) {
	root, first := os.Getenv("ELDEN_FACTORY_INSTALL"), os.Getenv("ELDEN_FIRST_IMG")
	if root == "" && first == "" {
		t.Skip("needs a factory install directory and a read-only PID 1 test image")
	}
	if !filepath.IsAbs(root) || !filepath.IsAbs(first) {
		t.Fatal("set both ELDEN_FACTORY_INSTALL and ELDEN_FIRST_IMG to absolute paths")
	}
	work := t.TempDir()
	for _, name := range []string{"Image", "guest.ext4.gz"} {
		src, err := os.Open(filepath.Join(root, name))
		if err != nil {
			t.Fatal(err)
		}
		dst, err := os.OpenFile(filepath.Join(work, name), os.O_WRONLY|os.O_EXCL|os.O_CREATE, 0600)
		if err != nil {
			src.Close()
			t.Fatal(err)
		}
		_, err = io.Copy(dst, src)
		src.Close()
		if closeErr := dst.Close(); err != nil || closeErr != nil {
			t.Fatalf("copy %s failed: %v, %v", name, err, closeErr)
		}
	}
	if err := install(work, os.Getuid(), size); err != nil {
		t.Fatal(err)
	}
	client, machine := filepath.Join(work, "instance/client"), filepath.Join(work, "instance/machine")
	if err := os.Link(filepath.Join(client, "known_hosts"), filepath.Join(machine, "known_hosts")); err != nil {
		t.Fatal(err)
	}
	for _, cmd := range []*exec.Cmd{
		exec.Command("e2fsck", "-fn", filepath.Join(machine, "docker.img")),
		exec.Command("python3", "../check_mmio.py", "--image", filepath.Join(machine, "Image"),
			"--first", first, "--disk", machine, "--key", filepath.Join(client, "id_ed25519"),
			"--client", filepath.Join(root, "bin/elden-docker")),
	} {
		cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
		if err := cmd.Run(); err != nil {
			t.Fatal(err)
		}
	}
}

func seed(t *testing.T, data []byte) []byte {
	t.Helper()
	var b bytes.Buffer
	w := gzip.NewWriter(&b)
	if _, err := w.Write(data); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func TestSeedAndIdentity(t *testing.T) {
	input := make([]byte, chunk*3)
	copy(input[4096:], marker("host"))
	copy(input[chunk*2:], marker("client"))
	dir := t.TempDir()
	client := filepath.Join(dir, "client")
	if err := os.Mkdir(client, 0700); err != nil {
		t.Fatal(err)
	}
	key, auth, err := identities(dir, client)
	if err != nil {
		t.Fatal(err)
	}
	disk := filepath.Join(dir, "disk")
	if err := expand(bytes.NewReader(seed(t, input)), disk, int64(len(input)), key, auth); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(disk)
	if err != nil || len(data) != len(input) || !bytes.Equal(data[chunk:chunk*2], input[chunk:chunk*2]) {
		t.Fatal("wrong disk layout")
	}
	if !bytes.HasPrefix(data[chunk*2:], []byte("restrict,port-forwarding,permitopen=\"127.0.0.1:*\",command=\"/etc/elden-command\" ssh-ed25519 ")) {
		t.Fatal("client is not restricted")
	}
	host := filepath.Join(dir, "restored")
	if err := os.WriteFile(host, data[4096:4096+slot], 0600); err != nil {
		t.Fatal(err)
	}
	pub, err := exec.Command("ssh-keygen", "-y", "-f", host).Output()
	known, e := os.ReadFile(filepath.Join(client, "known_hosts"))
	if err != nil || e != nil || !bytes.HasPrefix(known, append([]byte("elden-guest "), bytes.Join(bytes.Fields(pub)[:2], []byte(" "))...)) {
		t.Fatal("pinned host key does not match the guest")
	}
	if err := expand(bytes.NewReader(nil), disk, int64(len(input)), key, auth); err == nil {
		t.Fatal("overwrote existing disk")
	}
	for name, blob := range map[string][]byte{"missing": input[:chunk], "duplicate": append(input, input[:chunk]...),
		"unallocated": make([]byte, chunk), "short": input[:len(input)-1]} {
		if err := expand(bytes.NewReader(seed(t, blob)), filepath.Join(dir, name), int64(len(blob)), key, auth); err == nil {
			t.Errorf("accepted %s seed", name)
		}
	}
	bad := seed(t, input)
	bad[len(bad)-6] ^= 1
	if err := expand(bytes.NewReader(bad), filepath.Join(dir, "crc"), int64(len(input)), key, auth); err == nil {
		t.Fatal("accepted corrupt gzip")
	}
}

func TestProvisionIsPrivateAndOneTime(t *testing.T) {
	base := t.TempDir()
	source := make([]byte, chunk)
	copy(source, marker("host"))
	copy(source[4096:], marker("client"))
	for name, data := range map[string][]byte{"Image": []byte("kernel"), "guest.ext4.gz": seed(t, source)} {
		if err := os.WriteFile(filepath.Join(base, name), data, 0644); err != nil {
			t.Fatal(err)
		}
	}
	if err := install(base, os.Getuid(), int64(len(source))); err != nil {
		t.Fatal(err)
	}
	state := filepath.Join(base, "instance")
	for file, want := range map[string]os.FileMode{"client": 0700, "machine": 0700, "client/id_ed25519": 0600,
		"client/known_hosts": 0600, "machine/docker.img": 0600, "account": 0644} {
		if info, err := os.Stat(filepath.Join(state, file)); err != nil || info.Mode().Perm() != want {
			t.Errorf("bad mode or missing %s", file)
		}
	}
	if err := install(base, os.Getuid(), int64(len(source))); err == nil {
		t.Fatal("second installation overwrote a user's credentials")
	}
	if err := owner("0"); err == nil {
		t.Fatal("root must not own the client identity")
	}
	for _, value := range []string{"", "499", " 501", "+501", "65534", "501abc"} {
		if err := owner(value); err == nil {
			t.Errorf("invalid uid %q", value)
		}
	}
}
