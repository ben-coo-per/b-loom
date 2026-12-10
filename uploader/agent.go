package main

import (
	"log"
	"os/exec"
	"strings"
	"time"
)

const sweepEvery = time.Minute // how often expired clips are looked for

// cmdAgent runs in the background and deletes clips once they expire. It
// uploads nothing: a recording is only published when it is asked for.
func cmdAgent() error {
	c, err := client()
	if err != nil {
		notify("b-loom is not set up", err.Error())
		return err
	}
	log.Printf("agent started")
	for ; ; time.Sleep(sweepEvery) {
		sweep(c)
	}
}

func notify(title, body string) {
	q := func(s string) string {
		return `"` + strings.NewReplacer(`\`, `\\`, `"`, `\"`).Replace(s) + `"`
	}
	script := "display notification " + q(body) + " with title " + q(title)
	if err := exec.Command("/usr/bin/osascript", "-e", script).Run(); err != nil {
		log.Printf("notification: %v", err)
	}
}
