# Use a local model in the agent pane

Keep **GitHub Copilot** or **OpenCode** as the agent and choose where it
sends model requests. Intelligent Terminal calls these custom models **BYOK**
(bring your own key), even when the server needs no key. This changes the
agent pane, not the command palette's delegation settings.

## Try Ollama on Windows

1. Follow [Ollama's Windows setup](https://docs.ollama.com/windows) and
   download [qwen3:8b](https://ollama.com/library/qwen3:8b). In PowerShell,
   run `ollama list` to confirm `qwen3:8b` is installed locally. Keep Ollama
   running.
2. In Intelligent Terminal, open **Settings > Agents**. Under **Agent pane**,
   set **Agent** to **GitHub Copilot** or **OpenCode**. Use a Windows profile
   that doesn't override this choice.
3. Expand **Custom endpoint or local model**, select **Add endpoint**, and
   enter:

   | Field | Value |
   | --- | --- |
   | Base URL | `http://localhost:11434/v1` |
   | Model ID | `qwen3:8b` |
   | API key (optional) | Leave blank |

4. Choose **Add and Select**, then **Save**. Open the agent pane with
   <kbd>Ctrl+Shift+.</kbd> and wait for the agent to connect. Enter `/model`
   in the pane, not in PowerShell, to check the selection. If `qwen3:8b (BYOK)`
   is already selected, press **Esc**. Otherwise, select it and press **Enter**.
5. Send `Reply with just PONG. Do not use tools.` Expect `PONG`. To check
   where the request went, look for a successful `POST /v1/chat/completions`
   at that time in [Ollama's server log](https://docs.ollama.com/troubleshooting)
   (`%LOCALAPPDATA%\Ollama\server.log`). Run `ollama ps` right away to check
   that `qwen3:8b` is loaded. The reply alone doesn't prove local use.

Now try it on shell output. In PowerShell, run `git rev-parse --verify HEAD`
outside a Git repository. In the agent pane, ask: **Why did that command
fail, and where should I run it?** The answer should explain that Git needs
a repository, without you pasting the error.

If `/model` shows only the agent's built-in models, go back to
**Settings > Agents > Agent pane > Model**, select the **(BYOK)** entry and save. Use the
same setting to switch back to a built-in model. The picker shows models for
the current mode, not both lists together.

## Use another endpoint

Use the same Settings fields with the values below. Choose a model and server that
support **OpenAI-compatible Chat Completions**, streaming and tool calling.
Enter the API root, not the full `/chat/completions` URL. A Responses-only
endpoint won't work.

- **[LM Studio](https://lmstudio.ai/docs/developer/core/server):** Start the
  local server. For port `1234`, use `http://localhost:1234/v1` and copy the
  model's `id` from [the server's `/v1/models` list](https://lmstudio.ai/docs/developer/openai-compat).
  Leave the key blank unless you enabled server authentication.
- **[Azure OpenAI in Microsoft Foundry](https://learn.microsoft.com/azure/foundry/openai/api-version-lifecycle):**
  For a Chat Completions deployment with key authentication enabled, use
  `https://YOUR-RESOURCE-NAME.openai.azure.com/openai/v1/` with your resource
  name, the **deployment name** as Model ID, and the resource API key.
  This is a hosted endpoint, not a Foundry project URL. The provider receives
  the prompt and any included terminal context, and may charge for usage.

**Endpoint authentication is separate from agent sign-in.** The local Ollama
example needs no Ollama account. If the agent asks you to sign in,
use its sign-in flow, not the endpoint key field. Enter provider keys only in
**API key (optional)**, never in the URL, prompt or `settings.json`.
Intelligent Terminal stores keys in Windows Credential Manager. If Settings
shows **API key missing**, remove the endpoint and add it again with the key.
