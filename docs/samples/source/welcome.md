---
author: githubsync.koplugin
source: Sample content
tldr: A repository you own is the delivery route. Anything that can commit an EPUB to it can put something on your reading list.
---

# Your Own Paper, on Your Own Reader

*Why a plain Git repository makes a good newsstand*

This sample edition was written for the githubsync.koplugin repository. It exists so you can see what the bundled converter produces before you connect anything of your own. Everything in it is placeholder writing about the plugin itself.

The idea is small. A GitHub repository that you own holds a folder called epubs. KOReader mirrors that folder onto the device. Anything that can commit a file to the repository, whether that is you, a script, or an assistant on a schedule, can put something on your reading list.

There is no service in the middle to sign up for and no server to keep running. The repository is the queue. Adding a book is a commit, removing it is another, and the history shows what arrived and when.

That also means the sending side can be as simple or as elaborate as you like. You might drag one EPUB into the folder from a browser once a week. You might run the converter over a handful of bookmarked links on a Friday. Or you might let an agent assemble a small newspaper every morning from the feeds you actually care about.

## What travels back

Reading is not one way. When you highlight a passage or write a note, the plugin keeps one Markdown file per book in the notes folder. Reading statistics go to the stats folder. A finished book moves to the archive folder, after its highlights have been backed up.

Because the notes arrive as ordinary files in the same repository, the tool that sent you the edition can also read what you thought of it. An instruction written in the margin is waiting there the next time it looks.

## Try it

Copy this EPUB into the epubs folder of your reading repository, open Tools, choose GitHub Sync, then Sync now.
