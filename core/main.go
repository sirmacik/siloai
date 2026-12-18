package main

import (
	"errors"
	"fmt"
	"os"
)

var contract = "11"

func run(args []string) error {
	if showCommandHelp(args) {
		return nil
	}
	if len(args) == 1 && args[0] == "contract" {
		fmt.Println(contract)
		return nil
	}
	if len(args) > 0 && args[0] == "data_policy" {
		return dataPolicy(args[1:])
	}
	if len(args) > 0 {
		switch args[0] {
		case "secrets":
			return runSecrets(args[1:])
		case "trusted_inputs":
			return runTrustedInputs(args[1:])
		case "state_store":
			return runState(args[1:])
		case "seed_disk":
			return runSeedDisk(args[1:])
		case "layered_disk":
			return runLayeredDisk(args[1:])
		case "vm_browser_bridge":
			return runVMBrowserBridge(args[1:])
		case "vm_wait":
			return runVMWait(args[1:])
		case "images":
			return runImages(args[1:])
		case "project_image":
			return runProjectImage(args[1:])
		case "auth_clone":
			return runAuthClone(args[1:])
		case "browser":
			return runBrowser(args[1:])
		}
	}
	if len(args) > 0 && args[0] == "llm_mounts" {
		return runLLMMounts(args[1:])
	}
	if len(args) > 0 && args[0] == "project_home" {
		return runProjectHome(args[1:])
	}
	if len(args) > 0 && args[0] == "diagnostics" {
		return runDiagnostics(args[1:])
	}
	if len(args) > 0 && args[0] == "project_snapshot" {
		return runProjectSnapshot(args[1:])
	}
	if len(args) > 0 && args[0] == "home_snapshot" {
		return runHomeSnapshot(args[1:])
	}
	if len(args) > 0 && args[0] == "workspace" {
		return runWorkspace(args[1:])
	}
	return fmt.Errorf("usage: silo-core contract | data_policy | state_store | llm_mounts | project_home | diagnostics | project_snapshot | home_snapshot | workspace | project_image | images | browser | auth_clone | seed_disk | layered_disk | vm_browser_bridge | vm_wait | trusted_inputs | secrets")
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		var codeErr exitCodeError
		if errors.As(err, &codeErr) {
			if codeErr.msg != "" {
				fmt.Fprintln(os.Stderr, codeErr.msg)
			}
			os.Exit(codeErr.code)
		}
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
}
