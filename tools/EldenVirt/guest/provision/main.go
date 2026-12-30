// SPDX-License-Identifier: BSD-2-Clause-Patent
// First manual vm-start only. Build an instance privately, then publish once.
// No daemon, network, mounted filesystem, or shared SSH identity is required.
package main

import (
	"bytes"
	"compress/gzip"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"syscall"
)

const (
	base  = "/Library/EldenDocker"
	chunk = 1024 * 1024
	slot  = 1024
	size  = int64(8) << 30
)

func marker(kind string) []byte {
	return []byte(fmt.Sprintf("%-1024s", "ELDEN-EMPTY-"+kind+"-v1"))
}

func owner(s string) error {
	n, err := strconv.Atoi(s)
	if err != nil || n < 500 || n >= 65534 || strconv.Itoa(n) != s {
		return errors.New("expected a local administrator's UID")
	}
	return nil
}

func keypair(path string) ([]byte, error) {
	cmd := exec.Command("/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "elden-local", "-f", path)
	cmd.Env = []string{"PATH=/usr/bin:/bin", "HOME=/var/root"}
	if err := cmd.Run(); err != nil {
		return nil, err
	}
	pub, err := os.ReadFile(path + ".pub")
	if err != nil {
		return nil, err
	}
	parts := bytes.Fields(pub)
	if len(parts) < 2 || string(parts[0]) != "ssh-ed25519" || len(parts[1]) != 68 {
		return nil, errors.New("invalid Ed25519 public key")
	}
	return bytes.Join(parts[:2], []byte(" ")), nil
}

func identities(work, client string) ([]byte, []byte, error) {
	host := filepath.Join(work, "host")
	hostPub, err := keypair(host)
	if err != nil {
		return nil, nil, err
	}
	key, err := os.ReadFile(host)
	if err != nil {
		return nil, nil, err
	}
	pub, err := keypair(filepath.Join(client, "id_ed25519"))
	if err != nil {
		return nil, nil, err
	}
	known := fmt.Sprintf("elden-guest %s\n", hostPub)
	if err := os.WriteFile(filepath.Join(client, "known_hosts"), []byte(known), 0600); err != nil {
		return nil, nil, err
	}
	auth := fmt.Sprintf("restrict,port-forwarding,permitopen=\"127.0.0.1:*\",command=\"/etc/elden-command\" %s\n", pub)
	return key, []byte(auth), nil
}

// The two seed files are preallocated by mke2fs. Fill their data blocks,
// leaving inode sizes, metadata checksums and unallocated space unchanged.
func expand(source io.Reader, dest string, length int64, host, client []byte) error {
	if length <= 0 || length%chunk != 0 || len(host) == 0 || len(client) == 0 || len(host) > slot || len(client) > slot {
		return errors.New("invalid guest disk or key size")
	}
	r, err := gzip.NewReader(source)
	if err != nil {
		return err
	}
	defer r.Close()
	out, err := os.OpenFile(dest, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	defer out.Close()
	if err := out.Truncate(length); err != nil {
		return err
	}
	keys := []struct {
		mark, value []byte
		found       bool
	}{{marker("host"), host, false}, {marker("client"), client, false}}
	buf, hole := make([]byte, chunk), make([]byte, chunk)
	for offset := int64(0); offset < length; offset += chunk {
		if _, err := io.ReadFull(r, buf); err != nil {
			return err
		}
		if bytes.Equal(buf, hole) {
			continue
		}
		for i := range keys {
			k := &keys[i]
			at := bytes.Index(buf, k.mark)
			if at < 0 {
				continue
			}
			if k.found || at%4096 != 0 || bytes.Contains(buf[at+slot:], k.mark) {
				return errors.New("duplicate or misaligned guest key slot")
			}
			k.found = true
			for j := at; j < at+slot; j++ {
				buf[j] = '\n'
			}
			copy(buf[at:], k.value)
		}
		if _, err := out.WriteAt(buf, offset); err != nil {
			return err
		}
	}
	// Force gzip to check CRC/size. An extra concatenated payload is not a disk.
	if n, err := r.Read(buf[:1]); n != 0 || err != io.EOF || !keys[0].found || !keys[1].found {
		return errors.New("corrupt or unrecognized guest seed")
	}
	return out.Sync()
}

func install(root string, uid int, length int64) error {
	final := filepath.Join(root, "instance")
	if _, err := os.Lstat(final); !os.IsNotExist(err) {
		return errors.New("refusing to replace an existing Docker instance")
	}
	tmp, err := os.MkdirTemp(root, ".create-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(tmp)
	next := filepath.Join(tmp, "instance")
	client, machine := filepath.Join(next, "client"), filepath.Join(next, "machine")
	for _, path := range []string{next, machine, client, filepath.Join(client, "config")} {
		if err := os.Mkdir(path, 0700); err != nil {
			return err
		}
	}
	host, auth, err := identities(tmp, client)
	if err != nil {
		return err
	}
	seed, err := os.Open(filepath.Join(root, "guest.ext4.gz"))
	if err != nil {
		return err
	}
	defer seed.Close()
	if err := expand(seed, filepath.Join(machine, "docker.img"), length, host, auth); err != nil {
		return err
	}
	if err := os.Link(filepath.Join(root, "Image"), filepath.Join(machine, "Image")); err != nil {
		return err
	}
	account := filepath.Join(next, "account")
	if err := os.WriteFile(account, []byte(strconv.Itoa(uid)+"\n"), 0600); err != nil {
		return err
	}
	if err := os.Chmod(account, 0644); err != nil {
		return err
	}
	// The parent stays private until all writes and ownership changes finish.
	for _, part := range []string{"config", "id_ed25519", "id_ed25519.pub", "known_hosts", ""} {
		if err := os.Chown(filepath.Join(client, part), uid, -1); err != nil {
			return err
		}
	}
	if err := os.Chmod(next, 0755); err != nil {
		return err
	}
	return os.Rename(next, final)
}

func main() {
	syscall.Umask(0077)
	if os.Getuid() != 0 || os.Geteuid() != 0 || len(os.Args) != 2 || owner(os.Args[1]) != nil {
		os.Exit(2)
	}
	uid, _ := strconv.Atoi(os.Args[1])
	if err := install(base, uid, size); err != nil {
		fmt.Fprintln(os.Stderr, "Docker initialization failed:", err)
		os.Exit(1)
	}
}
