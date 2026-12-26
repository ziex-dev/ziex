import {
  commands,
  debug,
  DebugAdapterExecutable,
  DebugConfigurationProviderTriggerKind,
  EvaluatableExpression,
  ExtensionContext,
  extensions,
  languages,
  Range,
  window,
  workspace,
} from "vscode";

import { expressionAt } from "./expression";

// Reads the wasm's debug info for the built-in JavaScript debugger.
const dwarfExtension = "ms-vscode.wasm-dwarf-debugging";

const serverConfiguration = { type: "ziex", request: "attach", name: "Ziex: Debug Server" };

type AdapterCommand = { command: string; args: string[]; cwd?: string; env?: Record<string, string> };

export function activateDebugging(
  context: ExtensionContext,
  adapterCommand: (dir: string) => Promise<AdapterCommand>,
) {
  let prompted = false;
  context.subscriptions.push(
    languages.registerEvaluatableExpressionProvider(["zx", "mdzx"], {
      provideEvaluatableExpression(document, position) {
        const found = expressionAt(document.lineAt(position.line).text, position.character);
        if (!found) return undefined;
        return new EvaluatableExpression(new Range(position.line, found.start, position.line, found.end));
      },
    }),
    debug.registerDebugConfigurationProvider("ziex", {
      resolveDebugConfiguration(folder, config) {
        // F5 without a launch.json.
        const base = config.type ? config : serverConfiguration;
        return { cwd: folder?.uri.fsPath ?? workspace.workspaceFolders?.[0]?.uri.fsPath, ...base };
      },
    }),
    debug.registerDebugConfigurationProvider(
      "ziex",
      { provideDebugConfigurations: () => [serverConfiguration] },
      DebugConfigurationProviderTriggerKind.Dynamic,
    ),
    debug.registerDebugAdapterDescriptorFactory("ziex", {
      async createDebugAdapterDescriptor(session) {
        const { cwd: dir, lldbDap } = session.configuration;
        const { command, args, cwd, env } = await adapterCommand(dir ?? workspace.workspaceFolders?.[0]?.uri.fsPath ?? ".");
        if (!command) {
          throw new Error("Install the zx CLI, or open a project whose build.zig has a `zx` step.");
        }
        return new DebugAdapterExecutable(command, lldbDap ? [...args, "--lldb-dap", lldbDap] : args, { cwd, env });
      },
    }),
    debug.registerDebugConfigurationProvider(
      "chrome",
      {
        async provideDebugConfigurations() {
          if (!(await hasZx())) return [];
          return [
            {
              type: "chrome",
              request: "launch",
              name: "Ziex: Debug in Chrome",
              url: "http://localhost:3000",
              webRoot: "${workspaceFolder}",
            },
          ];
        },
      },
      DebugConfigurationProviderTriggerKind.Dynamic,
    ),
    debug.onDidStartDebugSession(async (session) => {
      if (prompted || !/^(pwa-)?(chrome|msedge)$/.test(session.type)) return;
      if (extensions.getExtension(dwarfExtension) || !(await hasZx())) return;
      prompted = true;
      const show = "Show Extension";
      const choice = await window.showInformationMessage(
        "Ziex: breakpoints in .zx files need the WebAssembly DWARF Debugging extension.",
        show,
      );
      if (choice === show) await commands.executeCommand("workbench.extensions.search", `@id:${dwarfExtension}`);
    }),
  );
}

async function hasZx(): Promise<boolean> {
  const files = await workspace.findFiles("**/*.zx", "**/{node_modules,.zig-cache,zig-out}/**", 1);
  return files.length > 0;
}
