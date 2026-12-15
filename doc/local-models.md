# Ask a local model why a command failed

Connect a model you already run, ask it about a Git error without copying
the output, then check your server log to confirm the request reached it.

## 1. Get the two values Terminal needs

Start your server with a local model that supports tool calls. Find its
**Base URL** below, then copy the PowerShell block to list the **Model IDs**
your server actually accepts.

| Server | Base URL |
| --- | --- |
| [Ollama](https://docs.ollama.com/openai) | `http://localhost:11434/v1` |
| [LM Studio](https://lmstudio.ai/docs/cli/serve/server-start) | `http://localhost:1234/v1` when started with `lms server start --port 1234` |
| [vLLM](https://docs.vllm.ai/en/stable/serving/online_serving/) or another OpenAI-compatible Chat Completions server | Use the server's API root, without the final `/chat/completions` |

```powershell
$url = (Read-Host 'Base URL').TrimEnd('/')
(Invoke-RestMethod "$url/models").data |
    Select-Object @{n='Base URL';e={$url}}, @{n='Model ID';e={$_.id}}
```

For example, with `qwen3:8b` installed in Ollama, copy this pair from the output:

```text
Base URL                  Model ID
--------                  --------
http://localhost:11434/v1 qwen3:8b
```

Use your own row, not the model's filename or display name. If the server
requires a key or doesn't expose `/models`, get the ID from its configuration
instead. Avoid models marked `:cloud` if you want local inference.

## 2. Connect once

1. In **Settings > Agents > Agent pane**, select **GitHub Copilot** or
   **OpenCode**. These agents support Terminal's **Custom endpoint or local model**
   setting. Expand it and choose **Add endpoint**.
2. Paste the **Base URL** and **Model ID**. Leave **API key** blank for a
   keyless server. Choose **Add and Select**, then **Save**.

## 3. Try it and verify which server answered

In a folder outside a Git repository, run:

```shell
git status
```

When Git reports `fatal: not a git repository`, press <kbd>Ctrl+Shift+.</kbd>
and ask **“Why did that fail? How can I find the right folder without creating
a new repository?”** Look for advice to switch to the existing checkout
rather than run `git init`. Check your local server's log
for a successful `POST /v1/chat/completions` at the time of your question.
`ollama ps` or `lms ps` shows loaded models, not which one received that request.

## Already using an agent CLI?

For a quick chat without changing Terminal settings, use
[`lms chat`](https://lmstudio.ai/docs/cli/local-models/chat) or run
[`ollama launch`](https://docs.ollama.com/integrations) to pick an agent.
You can also name one directly, for example:

```shell
ollama launch copilot
```

See the launcher instructions for [Copilot CLI](https://docs.ollama.com/integrations/copilot-cli),
[Claude Code](https://docs.ollama.com/integrations/claude-code),
[Codex](https://docs.ollama.com/integrations/codex) and
[OpenCode](https://docs.ollama.com/integrations/opencode). Launching a CLI
doesn't change the model selected in Terminal settings.

## Other setups

- **Another agent:** Configure its provider in the agent itself. If it supports
  ACP, see [how to add a custom agent](faq.md#4-can-i-use-a-custom-acp-compatible-agent-qwen-cline-goose-cursor-).
- **Hosted endpoint:** For [Azure OpenAI in Microsoft Foundry](https://learn.microsoft.com/azure/foundry/openai/api-version-lifecycle),
  use `https://YOUR-RESOURCE-NAME.openai.azure.com/openai/v1/`, the deployment
  name as **Model ID**, and the resource key if key authentication is enabled.
  The provider receives the prompt and included context and may charge for usage.
- **Authentication:** Enter provider keys only in **API key**. Terminal stores
  them in Windows Credential Manager. Agent sign-in is separate.
- **Switching back:** `/model` lists models in the current mode. To return
  from custom models (**BYOK**) to the agent's catalog, change **Model** in
  **Settings > Agents > Agent pane** and save.
