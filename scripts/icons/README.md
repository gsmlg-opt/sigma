# Original icon candidate pilot

This branch consumes an unpublished Duskmoon Web candidate. It is a local integration pilot, not a release dependency upgrade. The production package pins and lockfiles have not been advanced to a nonexistent version.

## Candidate setup

Build and synchronize the original icon packages in a local duskmoon-web checkout first. The candidate must contain Phoenix Original/Generated modules and built npm exports for @duskmoon-dev/icons and @duskmoon-dev/components/icon.

From this repository root:

~~~sh
export DUSKMOON_WEB_PATH=/absolute/path/to/duskmoon-web
node scripts/icons/use-candidate.mjs "$DUSKMOON_WEB_PATH" --check
node scripts/icons/use-candidate.mjs "$DUSKMOON_WEB_PATH" --link
~~~

The check reports the candidate checkout base SHA, whether it is dirty, the icon lock hash, and the exact package cohort. A dirty checkout is recorded with sourceCommit:null. The link action overrides local node_modules for the root and the listed application workspaces, preserves existing packages under .git, and links one React runtime and its types. It does not install, publish, or rewrite package.json or package lockfiles.

With DUSKMOON_WEB_PATH set, the umbrella Mix project overrides only duskmoon_phoenix to the candidate's Phoenix package. This is restricted to dev/test; production with the switch fails explicitly. The normal published dependency declarations stay unchanged. Resolve candidate dependencies in a prepared project environment, inspect any Mix lock changes, and run the focused commands below before accepting the pilot. Use a separate MIX_BUILD_PATH for candidate compilation.

~~~sh
MIX_BUILD_PATH=_build/icons-candidate mix deps.get
MIX_BUILD_PATH=_build/icons-candidate mix compile --warnings-as-errors
~~~

Restore local npm locations with:

~~~sh
node scripts/icons/use-candidate.mjs --restore
unset DUSKMOON_WEB_PATH
~~~

Restore does not revert the pilot source edits. Those edits require the new upstream interfaces; accepting them into a release requires a published, aligned Web cohort and a deliberate dependency update. Do not claim that the old published pins already supply these interfaces.

## Implemented scope

The message action and settings grid symbol contracts migrate together. Server definitions now call upstream dm_icon, while the original DOM IDs remain stable for JavaScript use references.

| Stable ID suffix | Original ID/role |
| --- | --- |
| message-icon-content-copy | action.copy |
| message-icon-pencil-outline | action.edit |
| message-icon-source-branch | ui:git-branch |
| message-icon-refresh | conversation.retry |
| message-icon-play-outline | ui:play |
| settings-grid-icon-plus | action.add |
| settings-grid-icon-pencil-outline | action.edit |
| settings-grid-icon-delete-outline | action.delete |

Both JavaScript consumers call originalIconUse. That helper only creates the existing svg/use reference structure: viewBox 0 0 24 24, fill none, stroke currentColor, width 2, round caps/joins, and decorative accessibility. It contains no geometry or icon provider. Referenced Phoenix definitions own the nodes and selected variant.

## Deferred scope

All other dm_mdi/dm_bsi callsites, provider trademarks, configurable icon names and session-specific status decisions remain on their current providers. This pilot does not alter chat actions, action eligibility, settings mutation handlers, permission policies, or session state. It does not rebuild the full UI.

## Verification

After linking the candidate:

~~~sh
node --test scripts/icons/pilot.test.mjs
MIX_BUILD_PATH=_build/icons-candidate mix compile --warnings-as-errors
~~~

Executed here: three Node tests resolve all eight server-declared definitions through the actual candidate catalogue, render the JavaScript use elements with React DOM, verify stable href IDs and outline attributes, and confirm both consumers use the shared helper. Candidate check/link and restore/relink were exercised.

Not executed for this application: HEEx compilation or rendering, Mix formatting, LiveView tests, DuskmoonBundler assets, or a connected browser session. A later isolated BEAM setup was used for upstream library checks only. Full asset acceptance additionally needs this repository's supported DuskmoonBundler native environment; historical notes are not evidence of this branch passing.
