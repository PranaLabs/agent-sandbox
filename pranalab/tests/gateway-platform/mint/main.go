// Command mint signs scoped-token v2 tokens for the T5 checks with the
// router's own authz package (v1.0.12). It reads a PKCS#8 PEM Ed25519 private
// key on stdin, or makes a throwaway one with -random, and prints one token.
//
//	mint [-random] KID NS NAME UID TTL
package main

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/x509"
	"encoding/pem"
	"fmt"
	"io"
	"os"
	"time"

	"sigs.k8s.io/agent-sandbox/sandbox-router/authz"
)

func main() {
	args := os.Args[1:]
	random := len(args) > 0 && args[0] == "-random"
	if random {
		args = args[1:]
	}
	if len(args) != 5 {
		fail(fmt.Errorf("usage: mint [-random] KID NS NAME UID TTL"))
	}
	var priv ed25519.PrivateKey
	if random {
		_, k, err := ed25519.GenerateKey(rand.Reader)
		check(err)
		priv = k
	} else {
		b, err := io.ReadAll(os.Stdin)
		check(err)
		blk, _ := pem.Decode(b)
		if blk == nil {
			fail(fmt.Errorf("no PEM block on stdin"))
		}
		k, err := x509.ParsePKCS8PrivateKey(blk.Bytes)
		check(err)
		var ok bool
		if priv, ok = k.(ed25519.PrivateKey); !ok {
			fail(fmt.Errorf("not an Ed25519 key"))
		}
	}
	ttl, err := time.ParseDuration(args[4])
	check(err)
	tok, err := authz.MintScopedTokenV2Sandbox(priv, args[0], args[1], args[2], args[3], ttl)
	check(err)
	fmt.Println(tok)
}

func check(err error) {
	if err != nil {
		fail(err)
	}
}

func fail(err error) { fmt.Fprintln(os.Stderr, "mint:", err); os.Exit(1) }
