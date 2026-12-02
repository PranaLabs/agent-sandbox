// Command mint makes a throwaway Ed25519 key pair and mints scoped-token v2
// tokens for test 5.3, with the router's own authz package. s-router-authz.sh
// builds it inside a checkout of v1.0.12 (the deployed router's version), so
// the token format is the one the router verifies.
//
//	mint keygen DIR KID                                   DIR/private.key, DIR/verification-keys.json
//	mint sandbox DIR KID NS NAME UID TTL                  a sandbox-scoped token
//	mint exact DIR KID NS NAME UID PORT METHOD PATH TTL   a token for one port, method and path
package main

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"time"

	"sigs.k8s.io/agent-sandbox/sandbox-router/authz"
)

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "mint:", err)
		os.Exit(1)
	}
}

func run(args []string) error {
	if len(args) < 3 {
		return fmt.Errorf("usage: mint keygen|sandbox|exact DIR KID ...")
	}
	dir, kid := args[1], args[2]
	if args[0] == "keygen" {
		pub, priv, err := ed25519.GenerateKey(rand.Reader)
		if err != nil {
			return err
		}
		if err := os.WriteFile(filepath.Join(dir, "private.key"), []byte(base64.StdEncoding.EncodeToString(priv)), 0o600); err != nil {
			return err
		}
		set := map[string]any{"keys": []map[string]string{{"kid": kid, "publicKey": base64.RawURLEncoding.EncodeToString(pub)}}}
		b, _ := json.Marshal(set)
		return os.WriteFile(filepath.Join(dir, "verification-keys.json"), b, 0o644)
	}
	raw, err := os.ReadFile(filepath.Join(dir, "private.key"))
	if err != nil {
		return err
	}
	priv, err := base64.StdEncoding.DecodeString(string(raw))
	if err != nil {
		return err
	}
	var tok string
	switch args[0] {
	case "sandbox":
		if len(args) != 7 {
			return fmt.Errorf("usage: mint sandbox DIR KID NS NAME UID TTL")
		}
		ttl, err := time.ParseDuration(args[6])
		if err != nil {
			return err
		}
		tok, err = authz.MintScopedTokenV2Sandbox(priv, kid, args[3], args[4], args[5], ttl)
		if err != nil {
			return err
		}
	case "exact":
		if len(args) != 10 {
			return fmt.Errorf("usage: mint exact DIR KID NS NAME UID PORT METHOD PATH TTL")
		}
		port, err := strconv.Atoi(args[6])
		if err != nil {
			return err
		}
		ttl, err := time.ParseDuration(args[9])
		if err != nil {
			return err
		}
		tok, err = authz.MintScopedTokenV2(priv, kid, authz.AuthorizationTarget{
			Namespace: args[3], SandboxName: args[4], SandboxUID: args[5], Port: port, Method: args[7], Path: args[8],
		}, ttl)
		if err != nil {
			return err
		}
	default:
		return fmt.Errorf("unknown command %q", args[0])
	}
	fmt.Println(tok)
	return nil
}
