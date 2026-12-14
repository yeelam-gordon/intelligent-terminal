# Run an agent with a local model

Already have [Ollama](https://docs.ollama.com/windows) and
[Copilot CLI](https://docs.ollama.com/integrations/copilot-cli)?
Paste this into a **shell tab** in Intelligent Terminal:

```shell
ollama launch copilot
```

Pick a **local** model that fits your machine, not one marked `:cloud`.
Try asking **“What does `git restore --staged` do? Don't run anything.”**
In another tab, run `ollama ps` to see the loaded model.
Prefer [OpenCode](https://docs.ollama.com/integrations/opencode)? Use:

```shell
ollama launch opencode
```

**That's all for the CLI.** Ollama launches the agent in that tab. It doesn't
set the model for Intelligent Terminal's docked agent pane.

```mermaid
flowchart LR
    A["Shell tab"] --> B["ollama launch copilot"] --> C["Copilot CLI"] --> D["Ollama"]
    E["Agent pane"] --> F["Settings → Agents"] --> G["Copilot or OpenCode"]
    G --> D
    G --> H["LM Studio or another compatible server"]
```

## Ask about your shell output in the agent pane

Use this path **instead of** `ollama launch` to get help with the command
you just ran. You need a Windows agent CLI and a running model server.

1. Pick your server. Run the matching PowerShell block to see the **Base URL**
   and **Model ID** values to use. Choose a local, tool-capable chat model.

   **[Ollama](https://docs.ollama.com/openai)** (for example, [qwen3:8b](https://ollama.com/library/qwen3:8b)):

   ```powershell
   $url = 'http://localhost:11434/v1'
   (Invoke-RestMethod "$url/models").data | Select-Object @{n='Base URL';e={$url}}, @{n='Model ID';e={$_.id}}
   ```

   **[LM Studio](https://lmstudio.ai/docs/cli/serve/server-start)** (authentication
   off): If the server isn't running, start it with `lms server start --port 1234`.
   If yours uses another port, substitute it below.

   ```powershell
   $url = 'http://localhost:1234/v1'
   (Invoke-RestMethod "$url/models").data | Select-Object @{n='Base URL';e={$url}}, @{n='Model ID';e={$_.id}}
   ```

2. In **Settings > Agents > Agent pane**, choose **GitHub Copilot** or
   **OpenCode**. Expand **Custom endpoint or local model** and select
   **Add endpoint**. Enter one row's **Base URL** and **Model ID**.
   Leave **API key** blank for a keyless local server. Select **Add and Select**,
   then **Save**.
3. In PowerShell, run `git rev-parse --verify HEAD` outside a Git repository.
   Open the agent pane with <kbd>Ctrl+Shift+.</kbd> and ask **“Why did that
   fail, and where should I run it?”** Look for an explanation that Git needs
   a repository. No need to paste the error.

To check where the request went, look for `POST /v1/chat/completions` at that
time in the [Ollama log](https://docs.ollama.com/troubleshooting) or
[LM Studio server logs](https://lmstudio.ai/docs/developer/core/server).
An answer alone doesn't prove local inference.

## Switch models or use a hosted endpoint

In the pane, `/model` lists models for the current mode. To switch between
custom models (marked **BYOK**) and the agent's own catalog, change **Model**
in **Settings > Agents > Agent pane** and save. Check for a profile-specific
agent override if your choice doesn't take effect.

For another OpenAI-compatible **Chat Completions** server, use its API root,
not the full `/chat/completions` URL. For example, with
[Azure OpenAI in Microsoft Foundry](https://learn.microsoft.com/azure/foundry/openai/api-version-lifecycle)
use `https://YOUR-RESOURCE-NAME.openai.azure.com/openai/v1/`, the deployment
name as **Model ID** and the resource key if key authentication is enabled.
Hosted providers receive the prompt and included context and may charge for use.

Enter a provider key only in **API key**. Intelligent Terminal stores it in
Windows Credential Manager. The agent's own sign-in requirements are separate.
