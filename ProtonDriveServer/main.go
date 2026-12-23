// sakura-drive lets a paired copy of Sakura use Proton Drive through the
// official Proton Drive CLI on this computer.
package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

func setting(name, fallback string) string {
	if v := os.Getenv(name); v != "" {
		return v
	}
	return fallback
}

func main() {
	log.SetFlags(0)
	home, err := os.UserHomeDir()
	if err != nil {
		log.Fatal(err)
	}
	dir := setting("SAKURA_DRIVE_DIR", filepath.Join(home, ".local/state/sakura-drive"))
	store := Store{dir}
	command := ""
	if len(os.Args) > 1 {
		command = os.Args[1]
	}
	switch command {
	case "serve":
		err = serve(store, dir)
	case "pair":
		var code string
		if code, err = store.newCode(); err == nil {
			fmt.Printf("Pairing code: %s\nEnter it in Sakura within 10 minutes. It works once.\n", code)
		}
	case "devices":
		err = store.with(false, func(st *state) error {
			for _, d := range st.Devices {
				fmt.Printf("%s  %s  paired %s\n", d.ID, d.Name, d.PairedAt.Format("2006-01-02"))
			}
			return nil
		})
	case "revoke":
		if len(os.Args) != 3 {
			err = errors.New("usage: sakura-drive revoke DEVICE_ID")
		} else {
			err = store.revoke(os.Args[2])
		}
	default:
		err = errors.New("usage: sakura-drive serve | pair | devices | revoke DEVICE_ID")
	}
	if err != nil {
		log.Fatal(err)
	}
}

func serve(store Store, dir string) error {
	address := setting("SAKURA_DRIVE_LISTEN", "127.0.0.1:8787")
	host, _, err := net.SplitHostPort(address)
	if err != nil {
		return err
	}
	if ip := net.ParseIP(host); ip == nil || !ip.IsLoopback() {
		return errors.New("SAKURA_DRIVE_LISTEN must be a loopback address; Tailscale provides the HTTPS address")
	}
	root := strings.TrimRight(setting("SAKURA_DRIVE_ROOT", "/my-files"), "/")
	if root != "/my-files" && !strings.HasPrefix(root, "/my-files/") {
		return errors.New("SAKURA_DRIVE_ROOT must be /my-files or a folder inside it")
	}
	attest, err := newAttestor(os.Getenv("SAKURA_DRIVE_APP_ID"), setting("SAKURA_DRIVE_ATTEST", "production"), appleRoot)
	if err != nil {
		return fmt.Errorf("%w; set SAKURA_DRIVE_APP_ID to TEAMID.bundle.id", err)
	}
	proton := newProton(setting("SAKURA_DRIVE_CLI", "proton-drive"), root)
	server, err := newServer(proton, store, attest, filepath.Join(dir, "transfers"), 10*time.Minute)
	if err != nil {
		return err
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	go func() {
		for now := range time.Tick(time.Minute) {
			server.clean(now)
		}
	}()
	web := &http.Server{Addr: address, Handler: server.handler(), ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout: 2 * time.Minute, MaxHeaderBytes: 16 << 10}
	go func() {
		<-ctx.Done()
		web.Close()
	}()
	log.Printf("sharing %s on %s", root, address)
	err = web.ListenAndServe()
	os.RemoveAll(server.tmp)
	if errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
}
