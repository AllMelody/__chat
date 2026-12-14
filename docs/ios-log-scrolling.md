# The iPhone log's scrolling

The log (`LogView` in `#!chat iOS/ConversationView.swift`) opens at its newest line. It stays there as lines arrive and as the keyboard comes and goes, until the user scrolls away. This code has been rewritten several times. Each piece below was settled by measuring on a device or in the simulator, and the obvious alternatives were tried and failed. Read this before changing the log's scrolling or the keyboard around it, and add what you measure.

## How it works

### In `LogView`

- **The bottom anchor:** `defaultScrollAnchor(.bottom)` with `ScrollPosition(edge: .bottom)`. The scroll view keeps its end in view itself as lines arrive and as its room changes. Every programmatic move to the end goes through `scrollToEnd()`, which also clears `isScrolledBack`.
- **A short log:** `defaultScrollAnchor(.top, for: .alignment)` sits a log shorter than its room at the top. To the scroll view, that top isn't the end, so the anchor doesn't hold it there when the room shrinks. `onScrollGeometryChange` watches `contentSize.height <= containerSize.height` and calls `scrollToEnd()` when it turns false, whether from the keyboard or one more line. A log not yet laid out (`containerSize.height == 0`) counts as all in view, so that its first real layout is a change the handler sees.
- **Sending:** `sentCount` changes and the log goes to its end, as in Messages.
- **Coming back from the background:** when `scenePhase` turns `.active`, the log goes to its end unless `isScrolledBack`. Only `onScrollPhaseChange` sets `isScrolledBack`, from where a user's scroll comes to rest (`.idle`).
- **The width, a turn late:** `.frame(width:)` is fed from `onGeometryChange` through a `Task`. Opening or closing the sidebar changes the log's width inside the sidebar's animation. Every line wraps again, and the scroll to the end would be animated too, sweeping the log across the screen. Taking the new width just after the animation, all at once, avoids that.
- **The keyboard and drags:** `.scrollDismissesKeyboard(.interactively)`. Scrolling above the keyboard leaves it up, and a drag down into it takes it down with the finger.

### Around it

- **`ConversationView`:** `.ignoresSafeArea(.keyboard, edges: followsKeyboard ? [] : .bottom)`, where `followsKeyboard` turns true once the composer first takes focus. On the folded screen, going Back to the list with the keyboard up makes UIKit restore that keyboard for an instant as the next conversation slides in: `keyboardWillShow`, then a zero-height `didShow` and a hide, within about 16 ms. A log that made room for it would spring back from below the screen.
- **The sidebar's selection setter (`Sidebar.swift`):** it resigns the first responder before the selection changes. The composer is destroyed with its conversation, and a keyboard that goes with its field vanishes at once instead of sliding away.
- **`ContentView.sidebarVisibility`:** it ignores the split view's writes while the app isn't active. In the background the system lays the app out narrow for a moment, and the split view closes the sidebar for it.

## Measured facts

- **Background snapshots:** in the background, iOS lays the app out several times for its snapshots, at sizes the screen never has, and one pass has no keyboard inset. A short log with the keyboard up came back at its top (offset equal to minus the top inset), though in no reported geometry did its content fit. So the short-log handler never fired. This happened on an unfolded iPhone Duo in portrait, every time.
- **Opening a log with tall rows:** a log about a screen long, whose rows wrap to several lines, opened at its top with its end under the composer. This happened on the folded screen in portrait, and with the code from before the return-from-background fix too. The scroll view seems to place a new log by its guess at the rows' heights, and the guess said it fit (14 rows, content 841 pt once measured, room 497 pt). Its first report comes before layout, with no room (content 12, container 0). That already read "doesn't fit", so the first real layout changed nothing and the short-log handler never fired. Before this was fixed, folding with the keyboard up once left a 62-line log near its top. After it, the same fold kept both that log and a 14-line one at their end.
- **`ScrollGeometry.containerSize`** already excludes `contentInsets`.
- **`onScrollGeometryChange` can lag:** as the keyboard rises it reports the pre-keyboard inset. It may not deliver the settled offset until the next layout, which can come in the background. An "at the end" flag derived from it read false while the screen showed the end. The geometry `onScrollPhaseChange` passes at `.idle` matches the screen.
- **`position.scrollTo(edge: .bottom)`** scrolls even when the position already holds that edge.
- **`withAnimation` around `scrollTo`** changed nothing: the short log's move to its end is a one-frame jump while the field rides up.

## Tried and dropped

Each of these looked right and failed when measured:

- **Tracking the newest row by its id** (`ScrollPosition(idType:)` with `scrollTargetLayout`, with or without `anchor: .bottom`): SwiftUI's "keep that row in view" lands past the end, by the composer's height, when the room changes, and it doesn't follow the keyboard.
- **Scrolling to the last row by hand on geometry changes:** it fights the anchors, and the log ends up with two resting places.
- **A non-lazy `VStack`:** the heights are exact, but a 1000-line log takes about 1 s to open, against 75 ms with the lazy stack.
- **`.transaction { $0.animation = nil }` or `disablesAnimations`** on the stack or the scroll view: neither stops the sidebar sweep, which is UIKit animating the scroll view's `bounds.origin`.
- **Deferring the content's width instead of the scroll view's:** no sweep, but the lazy stack's height estimate stops one pass short and leaves a 21 pt gap until the next line arrives.
- **Tracking "at the end" with `onScrollGeometryChange`** for the return from the background: it lags, as above.
- **For the folded screen's phantom keyboard,** ending editing in a child view controller's `viewWillDisappear`, or in SwiftUI's hooks (the selection going nil, `onDisappear`): both come too late. UIKit has preserved the keyboard by then, or the pop has finished. Only a keyboard put away before Back avoids the restore, and the system Back button gives no hook before the pop.
- **Starting a new conversation with `followsKeyboard` already true:** no difference, because the new view exists only once the keyboard's inset is gone.

## Checking a change

Run these on the unfolded screen and on the folded one:

1. Open a long log, and one about a screen long whose rows wrap to several lines: both open at their newest line.
2. Let lines arrive, once at the end and once scrolled back: the first follows them, the second stays put.
3. With a short log, focus the composer: the last line clears the keyboard.
4. With the keyboard up, go to the Home Screen and back, with a short log, a long one at its end, and a long one scrolled back by hand. The first two come back with the last line above the composer, and the third where it was left.
5. On the unfolded screen, open and close the sidebar: the log doesn't sweep, and stays at its end.
6. On the folded screen, go Back to the list with the keyboard up, then open a conversation: nothing springs up from below. Fold and unfold with the keyboard up: the log stays at its end.
7. Switch conversations with the keyboard up: the keyboard slides away.
8. Drag the log down into the keyboard: the keyboard follows the finger.
9. Send a line while scrolled back: the log goes to its end.

The simulator reproduces the layout cases; see "The simulator" in `docs/end-to-end-testing.md`. Drags and the feel of animations still need the phone.
