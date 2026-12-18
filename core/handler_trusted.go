package main

import (
	"fmt"
	"strings"

	"siloai/core/internal/trusted"
)

func runTrustedInputs(args []string) error {
	var policy, project, home, config string
	if err := parseOptions("trusted_inputs", args, map[string]*string{
		"policy": &policy, "project": &project, "home": &home, "config": &config,
	}, nil, "project", "home", "config"); err != nil {
		return err
	}
	masks, err := trusted.CheckInputs(policy, project, home, config)
	if err != nil {
		return err
	}
	if len(masks) > 0 {
		fmt.Println(strings.Join(masks, "\n"))
	}
	return nil
}
