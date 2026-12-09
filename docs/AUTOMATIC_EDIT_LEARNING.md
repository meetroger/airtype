# Automatic learning after insertion

Settings → AI → **Learn corrections made after insertion** is enabled by default. It uses the configured AI model even when AI enhancement is off. Existing manually authored correction pairs take priority.

After an ordinary dictation is pasted, Airtype watches only that captured editor. Fix a word there as you normally would. Airtype checks for edits when you leave the field, clear/send its contents, start the next recording, stop editing for 15 seconds, or reach the 60-second observation limit. A dedicated prompt asks the model to compare the pinyin or pronunciation of each candidate. A positive verdict for a pair such as `阿里昂 → Arion` makes it eligible for confirmation.

The **Learn this correction?** notice stays visible for 30 seconds without taking keyboard focus. Select **Learn** to save the displayed correction, or **Skip** to dismiss it. When several are shown, you can uncheck any you want to skip. Unanswered proposals expire. Subsequent transcriptions apply approved mappings locally before optional AI processing and include relevant spellings in vocabulary hints.

**Undo last learned correction** remains available in the menu bar and Settings → AI across app restarts. It restores the automatic rules from before the most recent approval. Settings also lets you remove individual entries or clear the entire learned list.

## Attribution and limits

- A successful system paste alone is insufficient: the tracker must observe the expected inserted text at its captured range within two seconds. Failed/uncertain delivery, history insertion, Save only, Copy & close and translation do not start automatic learning.
- Native Accessibility text areas/fields must expose selected ranges, character counts and bounded range reads. Unsupported editors simply skip learning. Password fields, protected content, secure keyboard input and known password-manager applications are excluded. The tracker never switches to a different editor.
- Up to 2,000 UTF-16 units of inserted text, with at most 128 units of surrounding context on each side, establish the baseline. Later readings stay at the same anchor, are capped at 4,096 units, and are made on a background task with per-AX-call timeouts. No full-field value or screenshot is requested. A missing, changed or oversized anchor is discarded.
- Word segmentation and a bounded diff extract up to three short replacements, each side 2–16 characters. The filter skips large length changes and accounts for pinyin when comparing Mandarin with Latin spelling. Number and time changes, grammatical homophones, and edits consisting entirely of punctuation, additions or deletions are excluded. A changed surrounding anchor or three failed reads abandons the observation.
- Readings occur roughly every 400 ms. Edits made and submitted between readings may be missed. An unavailable model or an invalid response leaves the candidate unconfirmed.
- Extraction and storage happen on this Mac. The model receives only the short before-and-after word pairs. Remote endpoints require **Allow editor text to be sent to remote AI**. Approved pairs persist in local preferences, with a maximum of 200 entries. Turning learning off stops observation and dismisses pending proposals. Existing learned mappings stay active until removed or undone.

## Validation

`scripts/check-personalization.sh` includes extraction, anchoring, idle/focus/clear/max settlement, baseline verification, failure abandonment, manual-rule priority, persistence and undo tests.

`sh scripts/check-edit-learning-native.sh` exercises the production paste service, AX reader, tracking loop and store against temporary native NSTextView editors, for English and Chinese corrections and disabled learning. It uses an isolated preferences suite and does not edit the user's vocabulary. A test host without Accessibility permission reports a skip without requesting new permission.

For manual validation, dictate into TextEdit, correct a product name, then switch fields. Verify that the notice leaves focus in the editor and that the rule appears in Settings only after selecting **Learn**. Repeat with **Skip**, with a proposal left unanswered, and with a sentence rewrite. Check that the next dictation applies an approved spelling and that Undo removes it.

## Arion reference

Reviewed [application/learning.go](https://github.com/AstraFoundry/Arion/blob/3b1acc1/packages/core/application/learning.go), [domain/learning.go](https://github.com/AstraFoundry/Arion/blob/3b1acc1/packages/core/domain/learning.go), and [bootstrap/learning.go](https://github.com/AstraFoundry/Arion/blob/3b1acc1/apps/desktop/bootstrap/learning.go). Airtype follows its baseline/settlement/word-correction approach, using Swift, Apple's local word tokenizer, a fixed insertion anchor and a separate local store with persistent batch undo.
