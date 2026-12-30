// Trusted SDK host. Only the pinned Claude Code child gets the sandboxed turn.
import { spawn } from "node:child_process";
import { pathToFileURL } from "node:url";
import { createInterface } from "node:readline";

const input = createInterface({input: process.stdin})[Symbol.asyncIterator]();
const read = async () => JSON.parse((await input.next()).value);
const emit = value => console.log(JSON.stringify(value));
const {sdk, command, server, model, settings} = await read();
const {query} = await import(pathToFileURL(sdk));
const tool = "mcp__canopy__canopy_propose_action";
const binary = command.at(-1);
const options = {
  pathToClaudeCodeExecutable: binary, model, cwd: process.cwd(),
  tools: [], allowedTools: [tool], permissionMode: "dontAsk",
  settingSources: [], settings: JSON.stringify(settings), persistSession: false, maxTurns: 1,
  strictMcpConfig: true,
  extraArgs: {"mcp-config": server, restricted: null, "disable-slash-commands": null, "include-hook-events": null},
  spawnClaudeCodeProcess({command: executable, args, env}) {
    if (executable !== binary) throw Error("Unexpected executable");
    return spawn(command[0], [...command.slice(1), ...args], {
      env, cwd: process.cwd(), stdio: ["pipe", "pipe", "ignore"]
    });
  }
};
emit({ready: true});
const {prompt, system, image} = await read();
const content = [{type: "text", text: prompt}];
if (image) content.push({type: "image", source: {type: "base64", media_type: "image/jpeg", data: image}});
async function* messages() {
  yield {type: "user", message: {role: "user", content}, parent_tool_use_id: null};
}
const session = query({prompt: messages(), options: {...options, systemPrompt: system}});
for await (const event of session) emit(event);
