package main

import "fmt"

var commandUsage = map[string]string{
	"auth_clone":                     "usage: silo-core auth_clone [-h] {refresh,list,status,clone} ...",
	"auth_clone list":                "usage: silo-core auth_clone list [-h] [--scan-dir SCAN_DIR]",
	"auth_clone status":              "usage: silo-core auth_clone status [-h] [--agent AGENT] [--identity IDENTITY]\n                        [--variant VARIANT]\n                        [target]",
	"auth_clone clone":               "usage: silo-core auth_clone clone [-h] [--agent AGENT] [--identity IDENTITY]\n                       [--variant VARIANT] [--source-variant SOURCE_VARIANT]\n                       [--path EXTRA_PATHS] [--agent-dir AGENT_DIRS]\n                       [--dry-run] [--safe] [--yes]\n                       source [target]",
	"auth_clone refresh":             "usage: silo-core auth_clone refresh [-h] [--agent AGENT] [--identity IDENTITY]\n                         [--variant VARIANT] [--dry-run] [--yes] [--force]\n                         [target]",
	"home_snapshot":                  "usage: silo-core home_snapshot [-h] {sync,init,default-init-dir,git-root} ...",
	"home_snapshot init":             "usage: silo-core home_snapshot init [-h] [--register] [--start START] [--containerfile]\n                 [--org ORG] [--distro DISTRO] [--layer {,base,custom,org}]\n                 [--auth-from AUTH_FROM] [--safe] [--yes] [--no-auth-prompt]\n                 [directory ...]",
	"home_snapshot sync":             "usage: silo-core home_snapshot sync [-h] [--start START] [--dry-run] [--verbose]",
	"home_snapshot default-init-dir": "usage: silo-core home_snapshot default-init-dir [-h] [--start START]",
	"home_snapshot git-root":         "usage: silo-core home_snapshot git-root [-h] [--start START]",
	"diagnostics":                    "usage: silo-core diagnostics [-h] {report,scan} ...",
	"diagnostics report":             "usage: silo-core diagnostics report [-h] --policy POLICY",
	"diagnostics scan":               "usage: silo-core diagnostics scan [-h] (--stdin | --root ROOT)",
	"seed_disk":                      "usage: silo-core seed_disk [-h] {build,list,detach} ...",
	"seed_disk build":                "usage: silo-core seed_disk build [-h] --out OUT --script SCRIPT [--nonce NONCE]\n                          [--file FILE]",
	"seed_disk list":                 "usage: silo-core seed_disk list [-h] seed",
	"seed_disk detach":               "usage: silo-core seed_disk detach [-h] --qmp QMP --device DEVICE --drive DRIVE\n                           --image IMAGE [--timeout TIMEOUT]",
	"layered_disk":                   "usage: silo-core layered_disk [-h] {layers,assemble,check,boot} ...",
	"layered_disk layers":            "usage: silo-core layered_disk layers [-h] directory",
	"layered_disk assemble":          "usage: silo-core layered_disk assemble [-h] --out OUT --boot-fs BOOT_FS\n                                [--boot-img BOOT_IMG] [--core-img CORE_IMG]\n                                --cmdline CMDLINE --kernel KERNEL\n                                --initrd INITRD [--arch {amd64,arm64}]\n                                [--layer LAYER]",
	"layered_disk check":             "usage: silo-core layered_disk check [-h] directory",
	"layered_disk boot":              "usage: silo-core layered_disk boot [-h] --arch {amd64,arm64} directory",
	"browser":                        "usage: silo-core browser [-h] [--start START] [--runtime RUNTIME] [--no-cache]\n                    [--volume]\n                    {init,build,up,down,status,ensure}",
	"images":                         "usage: silo-core images [-h] [--json] [--runtime RUNTIME]",
	"project_image":                  "usage: silo-core project_image [-h] [--start START] [--runtime RUNTIME] [--no-cache]\n                  [--context-only] [--candidate-manifest FILE] [--promote-candidate FILE IMAGE_ID]",
	"state_store":                    "usage: silo-core state_store [-h] --home HOME [--config CONFIG] [--project PROJECT]\n                      [--runtime RUNTIME] [--dry-run] [--source SOURCE]\n                      [--target TARGET] [--destination DESTINATION]\n                      {prepare,import,snapshot,runtime-dir}",
	"vm_browser_bridge":              "usage: silo-core vm_browser_bridge [-h] --runtime RUNTIME --container CONTAINER\n                            --port {9222,8931} --socket SOCKET\n                            [--max-connections MAX_CONNECTIONS]",
	"project_home":                   "usage: silo-core project_home [-h] [--start START] [--home HOME] [--runtime RUNTIME]\n                       [--config CONFIG] [--env-names ENV_NAMES]\n                       [--gh {true,false}] [--required REQUIRED] [--tree TREE]\n                       [--project-home PROJECT_HOME] [--agent AGENT]\n                       [--variant VARIANT] [--gateway-socket GATEWAY_SOCKET]\n                       [--configured-socket CONFIGURED_SOCKET]\n                       [--inherit {true,false}] [--seed {true,false}]\n                       [--browser {true,false}] [--browser-ensure] [--dry-run]\n                       [--check-inputs]\n                       {find,plan,prepare}",
	"data_policy":                    "usage: silo-core data_policy [-h] --home HOME --project PROJECT --agent AGENT\n                      [--identity IDENTITY] [--env-names ENV_NAMES]\n                      [--gh {true,false}] [--required REQUIRED]\n                      [--state-root STATE_ROOT] [--runtime RUNTIME]\n                      [--harden {true,false}] [--network NETWORK]\n                      [--gateway-socket GATEWAY_SOCKET] [--image IMAGE]\n                      [--config CONFIG] [--isolated] [--check-inputs]\n                      [--workspace-only]",
	"project_snapshot":               "usage: silo-core project_snapshot [-h] [--start START] [--agent AGENT] [--dry-run]\n                     {plan,create,list,review,diff,drop} [run_id]",
	"workspace":                      "usage: silo-core workspace [-h] --project PROJECT --destination DESTINATION\n                    [--exclude EXCLUDE] [--snapshot SNAPSHOT] [--guest GUEST]\n                    {create,import}",
	"llm_mounts":                     "usage: silo-core llm_mounts [--config FILE] HOME {none,ro,rw} [MOUNT ...]",
	"vm_wait":                        "usage: silo-core vm_wait {socket,pidfile,boot,file-match,ssh-banner} [options]",
	"secrets":                        "usage: silo-core secrets {list,resolve} --home HOME [--project PROJECT] [--env-file PATH]\n                         [--keyring SPEC] [--names NAMES]",
	"trusted_inputs":                 "usage: silo-core trusted_inputs [--policy POLICY] --project PROJECT --home HOME --config CONFIG",
}

func showCommandHelp(args []string) bool {
	if len(args) == 1 && (args[0] == "-h" || args[0] == "--help") {
		fmt.Println("usage: silo-core COMMAND [options]")
		fmt.Println("commands: contract data_policy state_store llm_mounts project_home diagnostics project_snapshot home_snapshot workspace project_image images browser auth_clone seed_disk layered_disk vm_browser_bridge vm_wait trusted_inputs secrets")
		return true
	}
	if len(args) < 2 {
		return false
	}
	usage, known := commandUsage[args[0]]
	if !known {
		return false
	}
	for _, arg := range args[1:] {
		if arg == "--" {
			break
		}
		if arg == "-h" || arg == "--help" {
			if command, ok := commandUsage[args[0]+" "+args[1]]; ok {
				usage = command
			}
			fmt.Println(usage)
			return true
		}
	}
	return false
}
