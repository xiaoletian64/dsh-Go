# Subagents and agent teams

When a task grows complex, the AI can delegate parts to subagents or coordinate several agents as a team. You can track progress and tasks in the app and tap any conversation to continue it.

## Subagents

A subagent is a child conversation launched from the current chat with its own context and tools. The chat header shows a **Subagents** capsule with the count, and its indicator breathes while any subagent is running.

Tap the capsule to view the lineage tree of tasks and states, and tap a row to open that conversation. If none were sent, it shows **No subagents sent**.

The parent chat’s usage panel and context tab show each task’s last model and cumulative tokens when reported by the host. Input includes cache reads and writes. The model shown is the one used for the last request. A pending selection stays out of the figures. The child’s own usage panel also shows its last model and gives an estimate when the billing model and rates are known.

## Finding subagents

- Chat header capsule: shows the team when Agent Teams is on, otherwise the number of subagents sent.
- **Subagents** in All features: opens **Chat details** directly on the subagents tab.

<!-- nav: chatChats,catalogAllFeatures,catalogSubagents -->
`Chats › All features › Subagents`

<!-- nav: chatChats,catalogAllFeatures,catalogChatDetails -->
`Chats › All features › Chat details`

## Moving between a parent and its subagents

A subagent chat takes its title from the assigned task. Tap the back button at the top left to return to the parent chat named there.

On a supported host, open a resumable DSH subagent and tap its title to open Chat details. In Info, tap Model. The change applies to this subagent starting with its next request. It leaves the parent chat's model and the default for new chats unchanged. One-shot subagents are read-only. If an older host cannot switch the model, follow the prompt to return to the parent chat.

## Agent teams

A team lets multiple agents in one lead chat divide work on a shared task board.

<!-- nav: chatChats,catalogAllFeatures,catalogAgentTeam -->
`Chats › All features › Agent team` · [Open](dshgo://open/agent-team)

The page has three tabs — **Members**, **Tasks** and **Messages**:

- **Members**: the lead chat is marked **Owner** and the active chat **Current**. On newer hosts, the list includes the lead and its direct, resumable subagents, not one-shot or external tasks. Tap a member to open their conversation. Long-press or right-click a resumable teammate, choose a provider and model, then tap Save. On hosts that support switching subagent models, the change applies only to that teammate, starting with their next request.
- **Tasks**: grouped by **To do**, **In progress** and **Done**. Tap a task to inspect state (**Ready to start**, **Waiting on dependencies**, **In progress**, **Completed**), **Dependencies** and **Write scopes** (flags **Overlapping write scopes** when two collide).
- **Messages**: messages exchanged between members; tap to read in full, or **Retry** if some couldn't be loaded.

## Turning the team on or off

Agent teams are a host engine capability. On hosts that support per-chat team switching (DSH 0.3.0 and later), tap **Turn on team mode** or **Turn off team mode** right on the team page for the current chat; turning it off keeps earlier teammates and tasks intact so you can turn it back on anytime. On older hosts where the host switch is off, the page says **Agent team is off** and offers **Turn on team**; when unsupported it says **No agent team on this host**; it cannot be turned on in Safe mode. Without an open chat it asks you to **Open a chat first**, and load failures show **Couldn’t load the team** with **Retry**.

Ask the AI in a chat to form a team and assign work on the task board.

## Subagent settings

<!-- nav: commonSettings,engineSettingsTitle,engineSubagentTitle -->
`Settings › Engine parameters › Subagent` · [Open](dshgo://open/subagent-settings)

- **Limits**: set maximum delegation depth and concurrent subagent count.
- **Model selection**: restrict which models subagents may use (**Keep at least one model**; **Add provider** first if none exist).

## Hive rooms and members

Tap a room card in Hive to open its discussion. Return to Hive to pick another room. Work continues while you are away. To pause the room, tap Stop everybody. Send a message to the room to resume work.

Each member has a seat. The same agent can occupy several seats, each with its own chat and settings. Open the member list to check each seat's model and progress. To address one member in the room, tap the reply button on their row and check the recipient before sending. Typing a name in the message leaves the recipient unchanged. If you have a direct connection to the device, tap the member's row to open their own chat.

Expand a member's row and tap the three dots to manage that seat. Available actions depend on the host version.

- Rename changes the member's nickname in the room. Rebind to new session detaches the previous chat and starts a fresh one the next time the member receives a message. Switching to another online agent keeps the seat and room history.
- Removing a member keeps their past room messages and their own chat.

To delete the entire room, choose Delete room from the room card menu and confirm. This stops work in the room and permanently deletes its discussion, task board and room attachments. Members keep their own chats and workspace files.

When creating a room, tap **Choose existing DSH chats**. Search the current host by title, model, or working directory, then select chats in the order you want. Your first selection replaces the suggested members. If you already configured members or picked who starts, the chats are added to that group. Use the member menu to change a nickname.

You can also select **Use the current DSH chat** in an individual member's settings. Each chat keeps its context and settings. Other members can read new messages in those chats after they join.

Open a task marked **Needs review** on the board to see checks and files. The board flags files last modified before the member took the task. It also flags later changes reported by other tasks to the same files in the same workspace, including files listed by direct prerequisites. Open a file to check its current contents or enter instructions for a follow-up review task. These hints rely on reported changes and timestamps and cannot verify every source dependency.

Even if a check fails, the member can list diagnostic plots or reports when finishing a task. Tap a file on its task card to preview images, SVG charts, PDF or text reports from the host that holds the file. Recent hosts return only file details for files larger than 2 MiB.

## Notifications for local external agents

The connected local external agent uses the notification settings for completion, errors, approvals and questions. Other screens show a banner. In the background, the app sends a system notification. Live activities can show when a task is running or waiting for you. Tap an alert to return to the chat and answer there. Sign-in questions have no separate alert.

Updates require an active attachment to the conversation. Switching chats or closing the app stops tracking the previous task. Your operating system decides whether to display a status chip or island.

## Changing a custom agent’s avatar

In the custom agents list, open the menu beside the agent and select “Choose avatar (this device only)”. The app keeps a square thumbnail on this device. Select “Restore default avatar” in the same menu to undo the change.

## Uninstalling Antigravity CLI

Open Antigravity in the host’s agent list, close its active chats and wait for any installation or sign-in to finish. Select “Uninstall Antigravity CLI” and confirm. This removes only the agy executable matching DSH Go’s download record. Other devices also lose access until it is reinstalled. Sign-in data and chat history stay on the host. Older installations without a record and replaced executables have no uninstall option.

## Uninstalling or reinstalling the Claude SDK

Open Claude Code in the selected host’s agent list. For an SDK installed by DSH Go, choose Uninstall Claude SDK at the bottom of the page. Close its active sessions and let any install or sign-in finish first. The host keeps an independently installed CLI, sign-ins, channels and saved conversations.

If the bundled runtime is missing, you can reinstall the component on the same page after uninstalling. All devices using this host share the component and need it installed to start sessions with it.

## Using MiniMax Code

Select MiniMax Code in the target host's agent list. If it is missing, expand the list of uninstalled agents and choose Install. The host installs `@minimax-ai/code` with npm, checks the version with `mcode --version` and starts `mcode acp`. If sign-in is required, run `mcode` on that host to sign in.

Existing custom entries and their history are preserved. Older hosts without a built-in entry can still use the MiniMax Code template under custom agents.

## Refreshing external agent history and models

On hosts that support paging, a long live chat opens with the most recent 30 turns and ongoing tasks. Scroll up to fetch earlier turns or tap **Load earlier turns** at the top. New replies keep arriving while you read. Older hosts load history as before.

To rename an external session, hold or right-click it in the sidebar and choose Rename, or tap the title in the current session’s details. The active session uses the host’s rename command when available. You can also give inactive ACP sessions and ACP sessions without that command a name on this device. Clear the local name to restore the original. Sharing and exports keep the original title.

Select the host and agent, then pull down on the chat list to refresh its history. You can filter by an existing project folder. ACP history depends on the agent's support for listing sessions. Reading it may start the agent on the host.

To clean up history, hold a saved conversation in the sidebar or right-click it on a computer. Close any active session first. Codex hosts that support archiving offer **Archive**. Claude hosts with deletion support offer **Delete permanently**. Confirming deletes the conversation and its subagent transcripts on the host for all clients.

If archiving is unavailable, **Hide on this device** keeps the conversation on the host. To bring it back, expand **Hidden on this device** at the bottom of that host and agent’s list and select **Show again**. Open and running conversations stay visible.

On a new device, open the model or mode picker in a new chat. If this device has no saved list, it asks the host for the last options this agent offered. Reading the list starts no session and leaves your defaults and permissions unchanged.

A new chat may show a cached model list. If the host changed its providers, open the model picker and start an empty session to check the current choices before sending anything. Drafts and attachments stay unsent. DSH can use different profiles for ACP and the web. Refreshing reads only the active profile.

In a connected external agent chat, open the model picker and tap Refresh available models. Codex bypasses the model list cache, Claude Code asks its SDK again, and ACP uses the options most recently reported by the session. If the refresh fails or returns no models, the previous list stays available. Refreshing leaves the selected model and any unsent draft unchanged.

In an external agent’s channel, tap Fetch models to see the context size, output limit, input and output types, tool support and reasoning levels the service reports. Tap Not returned this time to see saved IDs missing from this response. The list can be incomplete and may omit manually added models. Uncheck the ones to remove, or keep the filter active and tap Deselect all to clear that group. Confirm the selection and save the channel.

Multiple Claude slots can use the same model. The picker prefixes duplicate names with the slot ID and switches by slot. Antigravity lists its ACP server’s options. When the host reports a gateway model for unmatched requests, the picker also shows that fallback.

With a custom channel, the Codex menu shows models added to that channel. Refreshing the menu leaves the context limit of a running chat unchanged. To apply a new limit, wait for the current task to finish and restart the chat. See [Model settings](02-models.md).

## Things to know

- Team availability depends on the current host's engine and is disabled in Safe mode.
- Subagents belong to their parent chat: deleting the parent deletes its subagent conversations too.
- Data comes from the active host; while offline, the team page shows an offline notice.
