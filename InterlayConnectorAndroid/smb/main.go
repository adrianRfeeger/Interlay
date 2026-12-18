// Interlay's private, single-folder USB server. The activity owns stdin for
// the lifetime of the share. No paths or credentials in process arguments.
package main

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/base32"
	"encoding/json"
	"github.com/sonroyaalmerol/go-smb-server/smb/ntlmssp"
	"github.com/sonroyaalmerol/go-smb-server/smb/server"
	"github.com/sonroyaalmerol/go-smb-server/smb/vfs"
	"io"
	"io/fs"
	"iter"
	"log/slog"
	"os"
	"path"
	"strings"
	"sync"
	"time"
)

func safe(name string) bool {
	return fs.ValidPath(name) && !strings.ContainsAny(name, ":\\\x00") && !strings.HasPrefix(name, ".") && !strings.Contains(name, "/.")
}
func main() {
	input := bufio.NewScanner(os.Stdin)
	input.Buffer(make([]byte, 65536), 16<<20)
	if !input.Scan() || input.Text() != "Interlay-SAF-1" {
		return
	}
	replies := make(chan []byte)
	go func() {
		for input.Scan() {
			replies <- []byte(input.Text())
		}
		os.Exit(0)
	}()
	backend := &tree{replies: replies, output: json.NewEncoder(os.Stdout)}
	var secret [15]byte
	rand.Read(secret[:])
	password := base32.StdEncoding.EncodeToString(secret[:])
	creds := ntlmssp.NewMemoryCredentials()
	for _, domain := range []string{"", "WORKGROUP", "INTERLAY"} {
		creds.Add(domain, "interlay", password)
	}
	srv, err := server.New(server.WithAddr("127.0.0.1:0"), server.WithAuth(ntlmssp.NewServer(creds, "INTERLAY")),
		server.WithShares(vfs.NewDiskShare("PHONE", backend)), server.WithLogger(slog.New(slog.DiscardHandler)))
	if err != nil {
		return
	}
	time.AfterFunc(15*time.Minute, func() { os.Exit(0) })

	// The patched listener reports its ephemeral port on the second line.
	if _, err = io.WriteString(os.Stdout, password+"\n"); err != nil {
		return
	}
	_ = srv.ListenAndServe(context.Background())
}

// Only the Android activity holds the document tree URI. Requests and replies
// travel over private process pipes, with one outstanding operation at a time.
type tree struct {
	mu      sync.Mutex
	output  *json.Encoder
	replies <-chan []byte
	// Finder opens a directory repeatedly when probing individual names.
	// Cache only metadata and only for this process. Never cache file contents.
	listings map[string]listing
}
type listing struct {
	expires time.Time
	entries []entry
	names   map[string]*entry
}
type entry struct {
	Name      string
	Size      int64
	Directory bool
	Modified  int64
}
type reply struct {
	Item     *entry
	Children []entry
	Data     []byte
	Missing  bool
	Denied   bool
}

func (t *tree) ask(op, name string, offset int64, size int) (reply, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	var r reply
	if op == "list" || op == "stat" && name != "" {
		parent, leaf := name, ""
		if op == "stat" {
			parent, leaf = path.Split(name)
			parent = strings.TrimSuffix(parent, "/")
		}
		if cached, ok := t.listings[parent]; ok && time.Now().Before(cached.expires) {
			if op == "list" {
				return reply{Children: cached.entries}, nil
			}
			if item := cached.names[leaf]; item != nil {
				return reply{Item: item}, nil
			}
			return r, fs.ErrNotExist
		}
	}
	if err := t.output.Encode(map[string]any{"op": op, "name": name, "offset": offset, "size": size}); err != nil {
		return r, err
	}
	if err := json.Unmarshal(<-t.replies, &r); err != nil {
		return r, err
	}
	if r.Missing {
		return r, fs.ErrNotExist
	}
	if r.Denied {
		return r, fs.ErrPermission
	}
	if op == "list" {
		if t.listings == nil || len(t.listings) >= 4 {
			t.listings = make(map[string]listing)
		}
		names := make(map[string]*entry, len(r.Children))
		for i := range r.Children {
			names[r.Children[i].Name] = &r.Children[i]
		}
		t.listings[name] = listing{time.Now().Add(10 * time.Second), r.Children, names}
	}
	return r, nil
}
func (e entry) info() vfs.FileInfo {
	t := time.UnixMilli(e.Modified)
	return vfs.FileInfo{Name: e.Name, Size: e.Size, IsDir: e.Directory, CreationTime: t, LastAccess: t, LastWrite: t, ChangeTime: t}
}

type document struct {
	tree     *tree
	name     string
	item     entry
	children []entry
}

func (t *tree) Open(_ context.Context, opts vfs.OpenOptions) (vfs.Handle, error) {
	if opts.Disposition != vfs.DispositionOpen && opts.Disposition != vfs.DispositionOpenIf || opts.Append {
		return nil, fs.ErrPermission
	}
	name := strings.ReplaceAll(opts.Path, "\\", "/")
	if name != "" && !safe(name) {
		return nil, fs.ErrNotExist
	}
	r, err := t.ask("stat", name, 0, 0)
	if err != nil {
		return nil, err
	}
	if r.Item == nil {
		return nil, fs.ErrNotExist
	}
	return &document{tree: t, name: name, item: *r.Item}, nil
}
func (d *document) Close(context.Context) error                       { return nil }
func (d *document) Stat(context.Context) (vfs.FileInfo, error)        { return d.item.info(), nil }
func (d *document) Write(context.Context, int64, []byte) (int, error) { return 0, fs.ErrPermission }
func (d *document) Read(_ context.Context, offset int64, p []byte) (int, error) {
	if offset < 0 || d.item.Directory || len(p) > 1<<20 {
		return 0, fs.ErrPermission
	}
	r, err := d.tree.ask("read", d.name, offset, len(p))
	if err != nil {
		return 0, err
	}
	if len(r.Data) > len(p) {
		return 0, fs.ErrInvalid
	}
	if len(r.Data) == 0 {
		return 0, io.EOF
	}
	return copy(p, r.Data), nil
}
func (d *document) Enumerate(ctx context.Context, pattern string) iter.Seq2[vfs.FileInfo, error] {
	return func(yield func(vfs.FileInfo, error) bool) {
		if !d.item.Directory {
			yield(vfs.FileInfo{}, fs.ErrInvalid)
			return
		}
		if d.children == nil {
			r, err := d.tree.ask("list", d.name, 0, 0)
			if err != nil {
				yield(vfs.FileInfo{}, err)
				return
			}
			d.children = r.Children
		}
		for _, item := range d.children {
			if ctx.Err() != nil {
				return
			}
			match, _ := path.Match(pattern, item.Name)
			if !safe(item.Name) || strings.Contains(item.Name, "/") || pattern != "" && !match {
				continue
			}
			if !yield(item.info(), nil) {
				return
			}
		}
	}
}
