package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"syscall"

	"github.com/debdutdeb/review-mcp.nvim/internal/ipc"
	"github.com/debdutdeb/review-mcp.nvim/internal/mcp"
)

const version = "0.1.0"

func main() {
	log.SetOutput(os.Stderr)

	repo := flag.String("repo", ".", "path to git repository")
	socket := flag.String("socket", "", "explicit Unix socket path override")
	showVersion := flag.Bool("version", false, "print version and exit")
	flag.Parse()

	if *showVersion {
		fmt.Println(version)
		return
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	client := ipc.NewClient(*socket, *repo)
	srv := mcp.NewServer(os.Stdin, os.Stdout, client, version)

	if err := srv.Run(ctx); err != nil && !errors.Is(err, context.Canceled) {
		log.Printf("review-mcp error: %v", err)
		os.Exit(1)
	}
}
