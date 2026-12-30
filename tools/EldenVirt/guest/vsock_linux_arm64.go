// SPDX-License-Identifier: BSD-2-Clause-Patent
// Only the parent CID may reach the loopback SSH server. No Docker API listener
// on guest Ethernet, no generic forwarding service or third-party Go modules.
package main

import (
	"io"
	"log"
	"net"
	"os"
	"syscall"
	"unsafe"
)

const (
	afVsock = 40
	hostCID = 2
)

type sockaddrVM struct {
	family, reserved uint16
	port, cid        uint32
	flags            [4]byte
}

func bridge(client *os.File, slots chan struct{}) {
	defer func() { <-slots }()
	defer client.Close()
	ssh, err := net.DialTCP("tcp4", nil, &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 22})
	if err != nil {
		return
	}
	defer ssh.Close()
	done := make(chan struct{})
	go func() {
		_, _ = io.Copy(ssh, client)
		_ = ssh.CloseWrite()
		close(done)
	}()
	_, _ = io.Copy(client, ssh)
	_ = syscall.Shutdown(int(client.Fd()), syscall.SHUT_RDWR)
	_ = ssh.Close()
	<-done
}

func main() {
	listener, err := syscall.Socket(afVsock, syscall.SOCK_STREAM|syscall.SOCK_CLOEXEC, 0)
	if err != nil {
		log.Fatal(err)
	}
	defer syscall.Close(listener)
	local := sockaddrVM{family: afVsock, port: 2222, cid: ^uint32(0)}
	if _, _, e := syscall.Syscall(syscall.SYS_BIND, uintptr(listener),
		uintptr(unsafe.Pointer(&local)), unsafe.Sizeof(local)); e != 0 {
		log.Fatal(e)
	}
	if err := syscall.Listen(listener, 16); err != nil {
		log.Fatal(err)
	}
	slots := make(chan struct{}, 16)
	for {
		var peer sockaddrVM
		length := uint32(unsafe.Sizeof(peer))
		fd, _, e := syscall.Syscall6(syscall.SYS_ACCEPT4, uintptr(listener), uintptr(unsafe.Pointer(&peer)),
			uintptr(unsafe.Pointer(&length)), syscall.SOCK_CLOEXEC|syscall.SOCK_NONBLOCK, 0, 0)
		if e == syscall.EINTR {
			continue
		}
		if e != 0 {
			log.Fatal(e)
		}
		if length != uint32(unsafe.Sizeof(peer)) || peer.family != afVsock || peer.cid != hostCID {
			_ = syscall.Close(int(fd))
			continue
		}
		client := os.NewFile(fd, "vsock")
		select {
		case slots <- struct{}{}:
			go bridge(client, slots)
		default:
			_ = client.Close()
		}
	}
}
