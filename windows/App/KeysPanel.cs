using System.Drawing.Drawing2D;
using static SundayVoice.Strings;

namespace SundayVoice;

/// Clickable shortcut box: shows the keycaps, or a dashed "press any key" prompt while recording.
internal sealed class ShortcutBox : Panel
{
    private readonly KeyCaps caps = new();
    private readonly Label idle = new() { AutoSize = true, Font = Theme.Body(10f), UseMnemonic = false, BackColor = Color.Transparent };
    private readonly Label prompt = new() { AutoSize = true, Font = Theme.Body(10f, true), UseMnemonic = false, BackColor = Color.Transparent };
    private readonly Label hint = new() { AutoSize = true, Font = Theme.Body(8.8f), UseMnemonic = false, BackColor = Color.Transparent };
    private readonly BrandButton change;
    private readonly BrandButton cancel;
    private bool recording, ok, locked;

    internal event EventHandler? Pick;
    internal event EventHandler? Cancel;

    internal ShortcutBox(int width)
    {
        Size = new Size(width, 62);
        Margin = new Padding(0, 6, 0, 4);
        DoubleBuffered = true;
        ResizeRedraw = true;
        Cursor = Cursors.Hand;
        BackColor = Color.Transparent;
        change = new BrandButton(Get("keys.change"), ButtonKind.Link, (_, _) => Pick?.Invoke(this, EventArgs.Empty));
        cancel = new BrandButton(Get("keys.capture.cancel"), ButtonKind.Link, (_, _) => Cancel?.Invoke(this, EventArgs.Empty));
        prompt.Text = Get("keys.capture.prompt");
        hint.Text = Get("keys.capture.subhint");
        idle.Text = Get("keys.capture.boxIdle");
        idle.ForeColor = Theme.Muted;
        prompt.ForeColor = Theme.Text;
        hint.ForeColor = Theme.Muted;
        Controls.AddRange([caps, idle, prompt, hint, change, cancel]);
        foreach (Control child in new Control[] { caps, idle, prompt, hint }) child.Click += (_, _) => Clicked();
        Click += (_, _) => Clicked();
        AccessibleRole = AccessibleRole.PushButton;
        Layout += (_, _) => Arrange();
    }

    private void Clicked()
    {
        if (locked) return;
        if (recording) return;
        Pick?.Invoke(this, EventArgs.Empty);
    }

    internal void Show(Shortcut? shortcut, bool tested = false, bool isLocked = false)
    {
        recording = false;
        ok = tested;
        locked = isLocked;
        Cursor = isLocked ? Cursors.Default : Cursors.Hand;
        caps.Visible = shortcut is not null;
        idle.Visible = shortcut is null;
        if (shortcut is { } s) caps.Set(Get("keys.hold"), s.Caps(), opacity: isLocked ? 0.62 : 1);
        idle.Text = isLocked ? Get("keys.locked.noKey") : Get("keys.capture.boxIdle");
        change.Text = Get(shortcut is null ? "keys.add" : "keys.change");
        change.Visible = !isLocked;
        prompt.Visible = hint.Visible = cancel.Visible = false;
        AccessibleName = shortcut?.Display ?? idle.Text;
        Arrange();
        Invalidate();
    }

    internal void Record(string? text = null)
    {
        prompt.Text = text ?? Get("keys.capture.prompt");
        recording = true;
        caps.Visible = idle.Visible = change.Visible = false;
        prompt.Visible = cancel.Visible = true;
        hint.Visible = text is null;
        AccessibleName = prompt.Text;
        Arrange();
        Invalidate();
    }

    private void Arrange()
    {
        int right = Width - 14;
        change.Location = new Point(right - change.Width, (Height - change.Height) / 2);
        cancel.Location = new Point(right - cancel.Width, (Height - cancel.Height) / 2);
        caps.Location = new Point(14, (Height - caps.Height) / 2);
        idle.Location = new Point(14, (Height - idle.Height) / 2);
        prompt.MaximumSize = hint.MaximumSize = new Size(Width - cancel.Width - 60, 0);
        prompt.Location = new Point(30, 9);
        hint.Location = new Point(30, prompt.Bottom + 2);
    }

    protected override void OnPaintBackground(PaintEventArgs e)
    {
        using (var ground = new SolidBrush(Theme.Panel)) e.Graphics.FillRectangle(ground, ClientRectangle);
        var g = e.Graphics;
        Theme.Smooth(g);
        var r = new RectangleF(1, 1, Width - 3, Height - 3);
        using var path = Theme.Round(r, 10);
        using (var fill = new SolidBrush(Theme.Well)) g.FillPath(fill, path);
        if (recording)
        {
            using var dash = new Pen(Theme.Structure, 1.5f) { DashPattern = [5f / 1.5f, 3f / 1.5f] };
            g.DrawPath(dash, path);
            using var dot = new SolidBrush(Theme.Approval);
            g.FillEllipse(dot, 14, 14, 8, 8);
        }
        else if (locked)
        {
            using var dash = new Pen(Theme.Rule) { DashStyle = DashStyle.Dash };
            g.DrawPath(dash, path);
        }
        else
        {
            using var pen = new Pen(ok ? Theme.Approval : Theme.Rule, ok ? 1.5f : 1);
            g.DrawPath(pen, path);
        }
    }
}

/// The Keys page: Dictate and Dictate in English cards, extra keys and restore defaults.
internal sealed class KeysPanel : FlowLayoutPanel
{
    private readonly VoiceTray voice;
    private readonly int width;
    private readonly bool onboarding;
    private readonly Dictionary<(VoiceAction, bool), ShortcutBox> boxes = [];
    private readonly Label status;
    private readonly FlowLayoutPanel move;
    private readonly Label testStatus;
    private readonly FlowLayoutPanel testRow;
    private (VoiceAction Action, bool Extra)? recording;
    private bool mouseOnly;
    private ShortcutBox? mouseBox;
    private Label? mouseStatus;
    private bool testing;
    private Shortcut? offered;

    internal KeysPanel(VoiceTray voice, int width, bool onboarding)
    {
        this.voice = voice;
        this.width = width;
        this.onboarding = onboarding;
        FlowDirection = FlowDirection.TopDown;
        WrapContents = false;
        AutoSize = true;
        AutoSizeMode = AutoSizeMode.GrowAndShrink;
        Margin = new Padding(0);
        BackColor = Color.Transparent;
        status = Ui.Status(width);
        testStatus = Ui.Status(width - 40);
        move = Ui.Row();
        move.Visible = false;
        testRow = Ui.Row();
        Build();
        if (voice.Hooks is { } hooks) hooks.Captured += OnCaptured;
        HandleDestroyed += (_, _) =>
        {
            if (voice.Hooks is not { } h) return;
            h.Captured -= OnCaptured;
            if (recording is not null || testing) h.CancelCapture();
        };
    }

    private int Inner => width - 34;

    private void Build()
    {
        var settings = voice.Settings;
        bool pro = voice.IsPro;

        var dictate = new Card(width, proof: onboarding);
        dictate.Controls.Add(Ui.Row(Ui.CardTitle(Get("mode.dictate.name"), Inner - 180), new ModeBadge(Get("badge.freeAndPro"), false)));
        dictate.Controls.Add(Ui.Small(Get("mode.dictate.detail"), Inner, Theme.Text, 10f));
        dictate.Controls.Add(Ui.Small(Get("mode.dictate.example"), Inner, size: 9f));
        dictate.Controls.Add(BoxFor(VoiceAction.Dictate, extra: false, Inner, locked: false));
        var test = new BrandButton(Get("keys.test.start"), ButtonKind.Link, (_, _) => StartTest());
        testRow.Controls.AddRange([test, testStatus]);
        dictate.Controls.Add(testRow);
        dictate.Controls.Add(AutoEnter(VoiceAction.Dictate));
        Controls.Add(dictate);

        var english = new Card(width);
        english.Controls.Add(Ui.Row(Ui.CardTitle(Get("mode.english.name"), Inner - 190),
            new ModeBadge(Get(pro ? "badge.proCloudOnly" : "badge.proOnly"), true)));
        english.Controls.Add(Ui.Small(Get("mode.english.detail"), Inner, Theme.Text, 10f));
        if (pro)
        {
            english.Controls.Add(Ui.Small(Get("mode.english.example"), Inner, size: 9f));
            english.Controls.Add(BoxFor(VoiceAction.English, extra: false, Inner, locked: false));
            english.Controls.Add(AutoEnter(VoiceAction.English));
            if (!voice.InCloud) english.Controls.Add(Ui.Small(Get("keys.pro.note"), Inner));
        }
        else
        {
            var preview = new Card(Inner) { Margin = new Padding(0, 6, 0, 6) };
            preview.Controls.Add(Ui.Section(Get("keys.locked.previewLabel")));
            preview.Controls.Add(Ui.Small(Get("keys.locked.english.input"), Inner - 34, Theme.Muted, 9.5f));
            preview.Controls.Add(Ui.Small("→ " + Get("keys.locked.english.output"), Inner - 34, Theme.Text, 9.5f));
            english.Controls.Add(preview);
            english.Controls.Add(Ui.Row(new Chip(Get("keys.locked.inactiveTag"), false)));
            english.Controls.Add(BoxFor(VoiceAction.English, extra: false, Inner, locked: true));
            english.Controls.Add(Ui.Small(Get("keys.locked.storedInactive"), Inner, size: 9f));
            var upgrade = new BrandButton(Format("billing.upgradeButton", "19"), ButtonKind.Compact, async (_, _) => await voice.UpgradeAsync());
            english.Controls.Add(upgrade);
            if (!voice.SignedIn) english.Controls.Add(Ui.Small(Get("keys.locked.signInNote"), Inner, size: 9f));
        }
        Controls.Add(english);
        Controls.Add(MouseCard());

        Controls.Add(status);
        Controls.Add(move);

        var extras = Ui.Stack();
        extras.Visible = false;
        extras.Controls.Add(Ui.Small(Get("keys.advanced.body"), width));
        foreach (var action in new[] { VoiceAction.Dictate, VoiceAction.English })
        {
            bool lockedExtra = action == VoiceAction.English && !pro;
            var label = Ui.Small(Get(action == VoiceAction.Dictate ? "mode.dictate.name" : "mode.english.name"), 150, Theme.Text, 10f);
            label.Margin = new Padding(0, 22, 10, 0);
            label.MinimumSize = new Size(150, 0);
            var box = BoxFor(action, extra: true, width - 240, lockedExtra);
            var remove = new BrandButton(Get("keys.remove"), ButtonKind.Link, (_, _) => Save(action, true, null, announce: false));
            remove.Margin = new Padding(10, 24, 0, 0);
            remove.Visible = !lockedExtra && settings.Get(action, true) is not null;
            remove.Tag = (action, true);
            extras.Controls.Add(Ui.Row(label, box, remove));
        }
        if (!pro) extras.Controls.Add(Ui.Small(Get("keys.advanced.proLockedNote"), width, size: 9f));
        var disclosure = new BrandButton("›  " + Get("keys.advanced"), ButtonKind.Link);
        disclosure.Click += (_, _) =>
        {
            extras.Visible = !extras.Visible;
            disclosure.Text = (extras.Visible ? "⌄  " : "›  ") + Get("keys.advanced");
        };
        disclosure.Margin = new Padding(0, 10, 0, 4);
        Controls.Add(disclosure);
        Controls.Add(extras);

        var restore = new BrandButton(Get("keys.restore"), ButtonKind.Link, (_, _) => Restore());
        restore.Margin = new Padding(0, 12, 0, 0);
        Controls.Add(restore);
    }

    /// Explains which physical side button is which and assigns one by pressing it.
    private Card MouseCard()
    {
        var card = new Card(width);
        card.Controls.Add(Ui.Row(Ui.CardTitle(Get("mouse.title"), Inner - 180), new ModeBadge(Get("badge.freeAndPro"), false)));
        card.Controls.Add(Ui.Small(Get("mouse.explain"), Inner, size: 9.5f));
        if (Native.MouseButtonCount() < 5) card.Controls.Add(Ui.Small("!  " + Get("mouse.noSideButtons"), Inner, Theme.Text, 9.5f));
        mouseBox = new ShortcutBox(Inner);
        mouseBox.Show(voice.Settings.Get(VoiceAction.Dictate, true));
        mouseBox.Pick += (_, _) => StartRecording(VoiceAction.Dictate, true, mouse: true);
        mouseBox.Cancel += (_, _) => StopRecording();
        card.Controls.Add(mouseBox);
        var assign = new BrandButton(Get("mouse.assign"), ButtonKind.Ghost, (_, _) => StartRecording(VoiceAction.Dictate, true, mouse: true));
        var remove = new BrandButton(Get("keys.remove"), ButtonKind.Link, (_, _) => Save(VoiceAction.Dictate, true, null, announce: false))
        {
            Tag = (VoiceAction.Dictate, true), Visible = voice.Settings.Get(VoiceAction.Dictate, true) is not null
        };
        remove.Margin = new Padding(6, 12, 0, 0);
        card.Controls.Add(Ui.Row(assign, remove));
        mouseStatus = Ui.Status(Inner);
        card.Controls.Add(mouseStatus);
        return card;
    }

    private void Refresh(VoiceAction action, bool extra, bool tested = false)
    {
        var shortcut = voice.Settings.Get(action, extra);
        bool locked = action == VoiceAction.English && !voice.IsPro;
        boxes[(action, extra)].Show(shortcut, tested, locked);
        if (action == VoiceAction.Dictate && extra) mouseBox?.Show(shortcut);
    }

    private ShortcutBox BoxFor(VoiceAction action, bool extra, int boxWidth, bool locked)
    {
        var box = new ShortcutBox(boxWidth);
        box.Show(voice.Settings.Get(action, extra), isLocked: locked);
        box.Pick += (_, _) => StartRecording(action, extra);
        box.Cancel += (_, _) => StopRecording();
        boxes[(action, extra)] = box;
        return box;
    }

    private Control AutoEnter(VoiceAction action)
    {
        var stack = Ui.Stack();
        var check = Ui.Check(Get("keys.autoEnter.toggle"), voice.Settings.AutoEnter(action), Inner);
        var chat = Ui.Small(Get("keys.autoEnter.chatOnlyHint"), Inner - 24, size: 9f);
        var warn = Ui.Small("⚠  " + Get("keys.autoEnter.emailDocsWarning"), Inner - 24, Theme.Warning, 9f);
        chat.Margin = warn.Margin = new Padding(22, 0, 0, 4);
        chat.Visible = warn.Visible = check.Checked;
        check.CheckedChanged += (_, _) =>
        {
            chat.Visible = warn.Visible = check.Checked;
            voice.SetAutoEnter(action, check.Checked);
        };
        stack.Controls.AddRange([check, chat, warn]);
        return stack;
    }

    private void StartRecording(VoiceAction action, bool extra, bool mouse = false)
    {
        if (voice.Hooks is not { } hooks) return;
        StopRecording();
        testing = false;
        recording = (action, extra);
        mouseOnly = mouse;
        HideMove();
        Ui.SetStatus(status, null, true);
        if (mouse && mouseBox is not null) { mouseBox.Record(Get("mouse.prompt")); Ui.SetStatus(mouseStatus!, null, true); }
        else boxes[(action, extra)].Record();
        hooks.BeginCapture();
    }

    private void StopRecording()
    {
        voice.Hooks?.CancelCapture();
        if (recording is { } r) Refresh(r.Action, r.Extra);
        recording = null;
        mouseOnly = false;
    }

    private void StartTest()
    {
        if (voice.Hooks is not { } hooks || recording is not null) return;
        testing = true;
        offered = null;
        testRow.Controls.OfType<BrandButton>().Where(b => b.Tag is "use").ToList().ForEach(b => { testRow.Controls.Remove(b); b.Dispose(); });
        Ui.SetStatus(testStatus, Get("keys.test.prompt"), false);
        testStatus.ForeColor = Theme.Muted;
        testStatus.Text = Get("keys.test.prompt");
        hooks.BeginCapture();
    }

    private void OnCaptured(Shortcut? shortcut, bool timedOut)
    {
        if (testing)
        {
            testing = false;
            if (shortcut is null) { Ui.SetStatus(testStatus, timedOut ? Get("keys.capture.timeout") : null, false); return; }
            if (shortcut == voice.Settings.Get(VoiceAction.Dictate, false) || shortcut == voice.Settings.Get(VoiceAction.Dictate, true))
            {
                Ui.SetStatus(testStatus, Get("keys.test.ok"), true);
                Refresh(VoiceAction.Dictate, false, tested: true);
                voice.KeyTested();
                return;
            }
            offered = shortcut;
            Ui.SetStatus(testStatus, Format("keys.test.other", shortcut.Value.Display), false);
            var use = new BrandButton(Format("keys.test.useOther", shortcut.Value.Display), ButtonKind.Ghost, (_, _) =>
            {
                if (offered is { } o) HandleShortcut(VoiceAction.Dictate, false, o);
            }) { Tag = "use" };
            testRow.Controls.Add(use);
            return;
        }
        if (recording is not { } target) return;
        recording = null;
        bool mouse = mouseOnly;
        mouseOnly = false;
        var line = mouse ? mouseStatus! : status;
        if (shortcut is null)
        {
            Refresh(target.Action, target.Extra);
            if (timedOut) Ui.SetStatus(line, Get("keys.capture.timeout"), false);
            return;
        }
        if (mouse && shortcut.Value.Mouse == 0)
        {
            Refresh(target.Action, target.Extra);
            Ui.SetStatus(line, Get("mouse.notMouse"), false);
            return;
        }
        HandleShortcut(target.Action, target.Extra, shortcut.Value);
        if (mouse && voice.Settings.Get(target.Action, target.Extra) == shortcut)
            Ui.SetStatus(line, Format("mouse.assigned", shortcut.Value.Display), true);
    }

    private void HandleShortcut(VoiceAction action, bool extra, Shortcut shortcut)
    {
        Refresh(action, extra);
        if (shortcut.Problem() is { } problem) { Ui.SetStatus(status, Get(problem), false); return; }
        foreach (var other in boxes.Keys)
        {
            if (other == (action, extra) || voice.Settings.Get(other.Item1, other.Item2) != shortcut) continue;
            if (other.Item1 == action) { Ui.SetStatus(status, Format("ob.keys.already", shortcut.Display), false); return; }
            OfferMove(other, (action, extra), shortcut);
            return;
        }
        Save(action, extra, shortcut, announce: true);
    }

    private void OfferMove((VoiceAction, bool) from, (VoiceAction Action, bool Extra) to, Shortcut shortcut)
    {
        Ui.SetStatus(status, Format("keys.conflict.move", shortcut.Display, Get(from.Item1 == VoiceAction.Dictate ? "mode.dictate.name" : "mode.english.name")), false);
        HideMove();
        move.Controls.Add(new BrandButton(Get("keys.conflict.moveButton"), ButtonKind.Ghost, (_, _) =>
        {
            voice.Settings.Set(from.Item1, from.Item2, null);
            HideMove();
            Save(to.Action, to.Extra, shortcut, announce: true);
            Refresh(from.Item1, from.Item2);
        }));
        move.Controls.Add(new BrandButton(Get("keys.cancel"), ButtonKind.Link, (_, _) => { HideMove(); Ui.SetStatus(status, null, true); }));
        move.Visible = true;
    }

    private void HideMove()
    {
        foreach (Control c in move.Controls.Cast<Control>().ToList()) c.Dispose();
        move.Visible = false;
    }

    private void Save(VoiceAction action, bool extra, Shortcut? shortcut, bool announce)
    {
        voice.Settings.Set(action, extra, shortcut);
        voice.ApplyShortcuts();
        Refresh(action, extra);
        foreach (var remove in Controls.OfType<FlowLayoutPanel>().SelectMany(Descendants).OfType<BrandButton>())
            if (remove.Tag is (VoiceAction a, bool e) && a == action && e == extra) remove.Visible = shortcut is not null;
        if (announce && shortcut is { } s) Ui.SetStatus(status, Format("keys.capture.confirmedHold", s.Display), true);
        else Ui.SetStatus(status, null, true);
        if (action == VoiceAction.Dictate && !extra) Ui.SetStatus(testStatus, null, true);
    }

    private static IEnumerable<Control> Descendants(Control root)
    {
        foreach (Control child in root.Controls)
        {
            yield return child;
            foreach (var nested in Descendants(child)) yield return nested;
        }
    }

    private void Restore()
    {
        var restore = new TaskDialogButton(Get("keys.restore.confirmButton"));
        var page = new TaskDialogPage
        {
            Caption = Get("Title"), Heading = Get("keys.restore"), Text = Get("keys.restore.confirm"),
            Buttons = { restore, new TaskDialogButton(Get("keys.cancel")) }
        };
        if (TaskDialog.ShowDialog(FindForm()!, page) != restore) return;
        voice.Settings.RestoreDefaultShortcuts();
        voice.ApplyShortcuts();
        foreach (var key in boxes.Keys.ToList()) Refresh(key.Item1, key.Item2);
        foreach (var remove in Controls.OfType<FlowLayoutPanel>().SelectMany(Descendants).OfType<BrandButton>())
            if (remove.Tag is (VoiceAction, bool)) remove.Visible = false;
        Ui.SetStatus(status, Format("keys.capture.saved", voice.Settings.Get(VoiceAction.Dictate, false)?.Display ?? ""), true);
    }
}
