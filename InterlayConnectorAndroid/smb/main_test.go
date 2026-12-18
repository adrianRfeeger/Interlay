package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"github.com/sonroyaalmerol/go-smb-server/smb/vfs"
	"io"
	"io/fs"
	"net"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"
)

func TestShare(t *testing.T) {
	var out bytes.Buffer
	replies := make(chan []byte, 4)
	f := tree{output: json.NewEncoder(&out), replies: replies}
	ctx := context.Background()
	open := func(n string, d uint32) (vfs.Handle, error) {
		return f.Open(ctx, vfs.OpenOptions{Path: n, Disposition: d})
	}
	for _, bad := range []string{"../x", "sub\\..\\x", "/etc", "sub:stream", ".hidden", "sub/.x", "."} {
		if _, err := open(bad, 1); err == nil {
			t.Errorf("accepted %s", bad)
		}
	}
	for _, d := range []uint32{0, 2, 4, 5} {
		if _, err := open("sub/旅行.txt", d); err == nil {
			t.Fatal(d)
		}
	}
	if out.Len() != 0 {
		t.Fatal("invalid request reached Android")
	}
	replies <- []byte(`{"Item":{"Name":"旅行.txt","Size":2}}`)
	h, err := open("sub\\旅行.txt", 1)
	if err != nil {
		t.Fatal(err)
	}
	defer h.Close(ctx)
	if !strings.Contains(out.String(), "sub/旅行.txt") {
		t.Fatal(out.String())
	}
	if _, err = h.Write(ctx, 0, []byte("no")); !errors.Is(err, fs.ErrPermission) {
		t.Fatal(err)
	}
	replies <- []byte(`{"Data":"b2s="}`)
	b := make([]byte, 2)
	if _, err = h.Read(ctx, 0, b); err != nil || string(b) != "ok" {
		t.Fatal(err)
	}
	replies <- []byte(`{"Item":{"Directory":true}}`)
	top, err := open("", 1)
	if err != nil {
		t.Fatal(err)
	}
	defer top.Close(ctx)
	replies <- []byte(`{"Children":[{"Name":"sub"},{"Name":".hidden"}]}`)
	count := 0
	for i, err := range top.Enumerate(ctx, "*") {
		if err != nil || i.Name != "sub" {
			t.Fatal(i, err)
		}
		count++
	}
	if count != 1 {
		t.Fatal(count)
	}
}

func TestFinderMetadataProbes(t *testing.T) {
	var output bytes.Buffer
	replies := make(chan []byte, 3)
	replies <- []byte(`{"Children":[{"Name":"旅行.txt","Size":24}]}`)
	replies <- []byte(`{"Data":"b2s="}`)
	replies <- []byte(`{"Children":[]}`)
	tree := tree{output: json.NewEncoder(&output), replies: replies}
	if _, err := tree.ask("list", "sub", 0, 0); err != nil {
		t.Fatal(err)
	}
	r, err := tree.ask("stat", "sub/旅行.txt", 0, 0)
	if err != nil || r.Item == nil || r.Item.Size != 24 {
		t.Fatal(err)
	}
	if _, err = tree.ask("stat", "sub/missing", 0, 0); !errors.Is(err, fs.ErrNotExist) {
		t.Fatal(err)
	}
	if r, err = tree.ask("read", "sub/旅行.txt", 0, 2); err != nil || string(r.Data) != "ok" {
		t.Fatal(err)
	}
	if strings.Count(output.String(), "\n") != 2 {
		t.Fatal(output.String())
	}
}

// Exercise the same startup pipe the Android activity uses, including EOF.
func TestActivityLifecycle(t *testing.T) {
	if os.Getenv("INTERLAY_SMB_CHILD") == "1" {
		main()
		os.Exit(0)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestActivityLifecycle$")
	cmd.Env = append(os.Environ(), "INTERLAY_SMB_CHILD=1")
	in, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err = cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer in.Close()
	if _, err = io.WriteString(in, "Interlay-SAF-1\n"); err != nil {
		t.Fatal(err)
	}
	scanner := bufio.NewScanner(out)
	if !scanner.Scan() || len(scanner.Bytes()) != 24 || !scanner.Scan() {
		t.Fatal("startup handshake failed")
	}
	addr := "127.0.0.1:" + scanner.Text()
	conn, err := net.DialTimeout("tcp", addr, time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	in.Close()
	if err = cmd.Wait(); err != nil {
		t.Fatal(err)
	}
	if conn, err := net.DialTimeout("tcp", addr, time.Second); err == nil {
		conn.Close()
		t.Fatal("server still running")
	}
}
