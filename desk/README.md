# EntroDesk (based on RustDesk)

This branch is a fork of [RustDesk](https://github.com/rustdesk/rustdesk), with thanks to
Purslane Tech Pte. Ltd. and the RustDesk contributors. It adds the Desk Gateway changes: an
**operator** build that opens Macs through a mediator, and a **host** build for the Mac workers.
Building without `DESK_ROLE` gives stock RustDesk, unchanged.

It is licensed like RustDesk, under the GNU Affero General Public License v3.0 (see `LICENCE`).
All upstream copyright and licence notices are kept. The builds have their own name
(`DESK_APP_NAME`, default "EntroDesk"; bundle ID `com.entrox.entrodesk`) and icon, so they aren't mistaken for
official RustDesk apps.
This fork is not affiliated with or endorsed by the RustDesk project.

| Where | What |
| --- | --- |
| `src/desk/` | roles and locked settings (`mod.rs`), operator side (`operator.rs`), host checks (`host.rs`) |
| `flutter/lib/desk/` | the operator's home screen |
| `libs/desk-auth/` | tickets and signatures, shared with the mediator (vendored from desk-gateway) |
| `desk/build-macos.sh` | macOS build of either role; `.github/workflows/desk-macos.yml` runs it on GitHub |
| `desk/branding/` | the icon (`make_icons.py` draws it) |

Build settings: only `DESK_K1_KEYS` (the mediator's public keys) is required. The server address
is entered in the app, and hbbs/hbbr come from the mediator's signed answer, so nothing
domain-specific is built in. See the top of `desk/build-macos.sh` for the optional settings.

**Source for users (AGPL-3.0 section 13):** set `DESK_SOURCE_URL` to where this branch is
published; the app's home screen links to it. The mediator, host agent and the hbbs/hbbr patch live in
the desk-gateway repository.
