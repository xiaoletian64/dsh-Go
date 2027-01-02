# Workspaces

A workspace is a folder on the host where conversations read and write files — on this phone for the local engine, or on your computer or server for a remote host.

<!-- nav: catalogAllFeatures,catalogWorkspaces -->
`All features › Workspaces` · [Open](dshgo://open/workspaces)

Pinned workspaces appear first, followed by groups and then the rest, each showing its folder path and conversation count.

To switch workspaces, tap **All chats** or the current workspace name in the chat drawer. With five or more workspaces, you can search by name, folder path or group. The selection only changes when you tap a result.

Add **Workspace** to the swipe shortcuts in interface settings. Once the host's workspace list has loaded, swipe left in a chat and tap **Workspace** to switch directly.

To see multiple workspaces at once, choose **Project** in the switcher. Tap a project name to collapse or expand the group. Pinned chats come first within each project. Choose **All chats** to return to date groups.

When one registered workspace is inside another, choose **Project tree** in the switcher. Collapse a parent to hide its subprojects. Expand it to restore their previous open or closed states. Choose **Project** for a flat list. The drawer remembers your choice for each host. Chats stay in their original workspaces.

On the DSH sidebar, **Ungrouped** lists chats that the host has not assigned to a workspace, even before their first message. It appears when there are matching chats. With five or more, search by title, directory or session ID. Opening a result keeps your current workspace selected.

During a connection gap the drawer can show the last confirmed chat list and its refresh time for the same host, account and workspace. This read-only copy stays in memory for up to an hour. It does not survive an app restart or save message bodies or images.

## Managing workspaces

With multiple workspaces, select **View by folder** to collapse or expand their parent folders. Pinned workspaces stay at the top. Select **View by group** to return to your own groups. The folder view uses registered paths only and never scans the disk.

Choose **Group** for a workspace, then tap the plus sign beside an existing group to create a subgroup. Slashes remain part of the name. Tap a group to collapse or expand it. Search in the switcher still finds hidden workspaces. Drag a handle to reorder workspaces within a group. This device remembers grouping, expansion and order separately for each host.

Tap a workspace to open its actions:

- **Rename workspace**: changes the display name without moving or renaming the folder.
- Pin or unpin it, assign it to a group, or start a new conversation in that folder.
- **Import DeepSeek chats**: on supporting hosts, import historical DeepSeek chats into this workspace (each conversation becomes a chat), either directly **From the host’s DeepSeek account** or via **Choose an export ZIP** from DeepSeek settings. If cancelled or disconnected mid-way, chats already written are kept.
- **Remove workspace**: removes it from the list only; the folder and its conversations stay intact.

Tap **Add workspace** to pick a folder on the host and make it the active workspace.

On a remote host, Desktop, Documents and Downloads appear first when those folders exist in your home directory. When you enter a path with only the last folder missing, a **Create** button appears if the host allows creation in the parent folder. Check the new folder, then tap **Add** to register the workspace.

## Browsing and previewing files

Use the new folder icon in a writable directory to create a folder there. On Remote hosts that support uploads, original files go to the root of the chat’s workspace. Press and hold a file to download or share it.

<!-- nav: catalogAllFeatures,catalogFiles -->
`All features › Files`

Open **Files** from All features or the Files tab in **Chat details** to browse folders, search filenames, and upload files to the workspace root. Folders refresh automatically while the AI writes files.

Tap any file for built-in preview:

- Text, code, Markdown and tables;
- Images (zoom, share and save);
- Rendered HTML web pages and SVG graphics;
- Inline audio and video playback;
- ZIP archive directory browsing.

Files can also be shared, saved or opened in another app from the preview page.

## Notes

- Folders come from the active host; non-existent remote folders cannot be selected.
- Workspaces belong to their host; switching hosts shows that host's workspaces.
