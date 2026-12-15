# Run a model on your computer

**The same local model can answer requests from a shell tab and the docked
agent pane.** Start your model server once. Each client connects to it separately.

```mermaid
flowchart LR
    CLI["CLI in a shell tab"] --> Server["Local model server"]
    Pane["Agent in the docked pane"] --> Server
    Server --> Model["Model running on your computer"]
```

For example, `http://localhost:11434/v1` tells a client **where to send
requests**. `qwen3:8b` tells the server **which model to run**. A launcher
can fill these in for your [shell CLI](#run-a-cli-in-a-shell-tab). For the
[agent pane](#connect-the-agent-pane), enter them in Settings.

## Run a CLI in a shell tab

Pick **one** path. These commands don't configure the docked agent pane.

**[LM Studio](https://lmstudio.ai/docs/cli/local-models/chat):** Pick a model
and chat directly, without a coding agent.

```shell
lms chat
```

**[Ollama](https://docs.ollama.com/windows):** Choose a coding agent from the
[integration menu](https://docs.ollama.com/integrations).

```shell
ollama launch
```

To skip the picker, give Ollama the agent name. For example, with
[Copilot CLI](https://docs.ollama.com/integrations/copilot-cli):

```shell
ollama launch copilot
```

Other shortcuts include [Claude Code](https://docs.ollama.com/integrations/claude-code)
(`ollama launch claude`), [Codex](https://docs.ollama.com/integrations/codex)
(`ollama launch codex`) and [OpenCode](https://docs.ollama.com/integrations/opencode)
(`ollama launch opencode`). Run `ollama launch --help` for your installed version's list.

**Another CLI or server?** In your CLI's provider settings, check that it
supports your server's API, then use the server's [base URL and model ID](#1-find-your-endpoint-and-model).

For local inference, choose a local model, not one marked `:cloud`. Ask
**“What does `git restore --staged` do? Don't run anything.”** In another
tab, run `ollama ps` or `lms ps` to see which models are loaded.

## Connect the agent pane

To ask about your recent shell output without pasting it, connect the pane
to an OpenAI-compatible **Chat Completions** endpoint. Choose a model that
supports tool calls.

### 1. Find your endpoint and model

| Server | Base URL | Model ID |
| --- | --- | --- |
| [Ollama](https://docs.ollama.com/openai) | `http://localhost:11434/v1` | An installed model, for example `qwen3:8b` |
| [LM Studio](https://lmstudio.ai/docs/cli/serve/server-start) | `http://localhost:1234/v1` if started with `lms server start --port 1234` | The ID advertised by the server |
| [vLLM](https://docs.vllm.ai/en/stable/serving/online_serving/) or another compatible server | Copy the API root from the server, without the final `/chat/completions` | The served model name, which may differ from the file name |

**Not sure of the ID?** For a keyless local server with a `/models` route,
paste this into PowerShell and enter the Base URL from the table. Pick one
row. If the server doesn't list models, use the ID from its configuration.

```powershell
$url = (Read-Host 'Base URL').TrimEnd('/')
(Invoke-RestMethod "$url/models").data |
    Select-Object @{n='Base URL';e={$url}}, @{n='Model ID';e={$_.id}}
```

### 2. Connect and try it

1. In **Settings > Agents > Agent pane**, select **GitHub Copilot** or
   **OpenCode**. These are the two agents that support Terminal's **Custom endpoint
   or local model** setting. Expand it and choose **Add endpoint**.
2. Enter the **Base URL** and **Model ID**. Leave **API key** blank for a
   keyless server. Otherwise, enter the provider key here, not in the URL.
   Choose **Add and Select**, then **Save**.
3. In PowerShell, run `git rev-parse --verify HEAD` outside a Git repository.
   Open the pane with <kbd>Ctrl+Shift+.</kbd> and ask **“Why did that fail,
   and where should I run it?”** Look for an explanation that Git needs a repository.

Check your server's request log for `POST /v1/chat/completions` at that time.
An answer alone doesn't prove local inference. Intelligent Terminal stores
provider keys in Windows Credential Manager. Agent sign-in is separate.

### What if my setup isn't listed?

- **Hosted model instead of local?** For [Azure OpenAI in Microsoft Foundry](https://learn.microsoft.com/azure/foundry/openai/api-version-lifecycle),
  use `https://YOUR-RESOURCE-NAME.openai.azure.com/openai/v1/`, the deployment
  name as **Model ID**, and the resource key if key authentication is enabled.
  The hosted provider receives the prompt and included context and may charge for usage.
- **Different agent?** Use its own model configuration. If it supports ACP,
  follow the [custom agent instructions](faq.md#4-can-i-use-a-custom-acp-compatible-agent-qwen-cline-goose-cursor-)
  to connect it to the pane. Adding an ACP agent is different from adding a model endpoint.
- **Different API?** A Responses-only or Anthropic-only endpoint won't work in
  the shared setting. Use a CLI that speaks that API or enable a compatible
  Chat Completions endpoint on your server.
- **Wrong models in `/model`?** The picker shows the current mode. Switch
  between custom models (marked **BYOK**) and the agent's catalog under
  **Settings > Agents > Agent pane > Model** and save. Check for a profile-specific
  agent override if your choice doesn't take effect.
