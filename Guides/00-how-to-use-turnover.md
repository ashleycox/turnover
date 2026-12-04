# How to use TurnOver

TurnOver is a screen reader for the Mac: a second choice beside VoiceOver, not an add-on to it. While TurnOver is on,
it reads everything, with its own voice and the keys you already know, password fields and macOS's own prompts
included, and VoiceOver is off. Turn TurnOver off and VoiceOver comes back. If you'd rather VoiceOver kept some apps,
it can: see Keeping some apps with VoiceOver, below.
This page is the short tour. Each section links to the guide that goes into detail.

## Three things to remember

1. **Command Control Comma** is the way in to everything TurnOver: press it, hear "TurnOver", then a letter. M is the
   TurnOver menu, S the Settings window, K the keyboard style, H these guides. Any other key reads the list.
   **Command Control M** opens the menu in one press. The menu is short: This app, Settings, Keys, Tools, Help,
   Support TurnOver, Quit. Every setting lives in the Settings window, in sections down the side.
2. **Command Control Period** turns TurnOver off and on, from anywhere. Off, VoiceOver reads as usual.
3. If TurnOver ever stops responding, VoiceOver comes on within a few seconds and TurnOver starts again.

Everything else is the keys of the screen reader you already know. See [The TurnOver layer](the-turnover-layer.html).

## Keeping some apps with VoiceOver

If VoiceOver reads an app better for you, it can keep that app while TurnOver reads the rest. In the app, press
**Command Control Shift T**: VoiceOver takes it over, and TurnOver remembers your choice. The same key gives it back
to TurnOver.

The first press turns on **Readers per app** (Settings, Screen reader behaviour). The list of VoiceOver's apps is
under Tools in the TurnOver menu. More in [TurnOver and VoiceOver](coexist.html).

## Choose your keys

TurnOver speaks three screen readers' keys. Press Command Control Comma, then K, until you hear the one you want:

- **VoiceOver keys** (the Mac style). [Every key](keys-voiceover.html). VO is Control and Option together (or Caps
  Lock); VO arrows move, VO Space presses, VO Shift Down goes into things, VO U is the rotor.
- **NVDA keys** (the Windows style). [Every key](keys-nvda.html). Caps Lock is the NVDA key; Caps Lock L reads
  the line, Caps Lock A reads to the end, Caps Lock F7 lists the links and headings, H and K jump by heading and link
  on a web page.
- **JAWS keys**. [Every key](keys-jaws.html). JAWS's laptop layout: Caps Lock U, I and O for lines, J, K and L for
  words, Caps Lock Z for the virtual cursor, Caps Lock F6 and F7 for the lists.

The style changes which keys you press, never what TurnOver can do. [Keyboard styles](keyboard-styles.html) explains the
differences and how the three fit on a Mac keyboard.

## Reading

Arrow through text, documents, web pages and messages; say all reads to the end and stops where you were. In a web
page or a message, single letters jump by heading, link, button or form field, and Return or Space presses. See
[Reading and say all](reading-and-say-all.html).

## The apps

TurnOver reads every app. For the ones people use most, it adds keys and reading of its own: Mail, Messages and
WhatsApp, Word and Excel, Safari, Music, Podcasts, Calendar, Pages, Numbers, Keynote, Terminal, Steam and more.
Each app's own keys are listed at the end of the key pages, and described in [The apps](the-apps.html). An app that
VoiceOver does better can stay VoiceOver's: Command Control Shift T.

## When something isn't read well

- **Screen recognition** reads the window as text with Command Control Comma, then R. Use Command Control Comma,
  then E for live controls. With VoiceOver keys, press VO-Shift-Y twice for live controls. With NVDA or JAWS keys,
  press TurnOver-R twice. Use your usual navigation and activation keys in the result. Use the same recognition
  key once to leave, or set it to start automatically in the TurnOver menu, This app.
  With VoiceOver keys, use VO-I to find a recognised item by name and VO-U to find one by kind. Selecting an
  item there moves the reading cursor. VO-Space requests its default action, and VO-Shift-Space can click a
  visible control at the reading cursor. VO-Shift-M opens Actions for that item, and VO-Shift-H reads its help
  or tooltip. TurnOver groups controls into toolbars and panes when it can see the divisions between them.
  It can use a clearly bounded toolbar to recognise icon buttons that have no captions. Pause on an unnamed
  icon or choose **Describe icon** to hear a possible description. TurnOver can describe some simple shapes
  directly and can use Apple's on-device image model for other icons when the model is available.
  Find, text review and the window-part commands use the recognised window. When TurnOver can identify an open
  menu or a modal dialog, navigation stays inside it until it closes. Tab starts from your current reading position.
  When TurnOver recognises a keyboard-only menu, Up and Down move the application's highlight. Press Return
  on the highlighted choice to activate it.
  If an app or a virtual machine has its own keyboard navigation, choose **Use application keyboard
  navigation** from Actions. Tab, the arrows, Space and Return go to the app. TurnOver follows its focus when
  it can see the new focus outline after Tab, even if it cannot identify the kind of control. Use your
  TurnOver navigation keys to read around it, or choose
  **Use screen recognition navigation** from Actions to have Tab move through the recognised controls again.
  If TurnOver has yet to find a control it can tab to, each Tab goes to the application until recognised controls appear.
  Press Command Control Comma, then O, or choose **Inspect current control** from Actions to hear the item’s
  name, recognised role, value, state and available actions without changing it. To assign another shortcut,
  open the TurnOver menu, then Keys, My own keys, Give a key to a command.
  Choose **Find nearby controls** from Actions to scan more closely around your current item while keeping your
  place. When you pause on a small unlabelled control, TurnOver can briefly hover to get the app’s tooltip.
  **Read tooltip** also lets you request the caption drawn by the app, then restores the pointer.
- **Plugins** teach TurnOver an app: its names for things, its keys, what to read. Anyone can write one, as data, no
  programming needed, and share it. See [Plugins](plugins.html).
- **Give the app to VoiceOver** with Command Control Shift T.

## Help and problems

- **Keyboard help:** the TurnOver menu, Keys, then keyboard help: every key says what it does without doing it.
- **Every shortcut here:** Command Control Comma, then Slash: the keys that work where you are, in a list.
- **Something wrong:** [Troubleshooting and feedback](troubleshooting-and-feedback.html). Reports go through GitHub,
  where everyone can see and help with them.
- **What TurnOver does with your data:** [Privacy and security](privacy-and-security.html).

TurnOver is free and open source, made in spare time. The code, the plugins and the ways to help are at
github.com/TurnOver-For-Mac/turnover.
