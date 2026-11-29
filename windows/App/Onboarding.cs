using static SundayVoice.Strings;

namespace SundayVoice;

internal enum Step { Start, Pro, Mic, Keys, Model, Try, Done }

/// First-run setup: Start (Free Local or Pro) → Mic check → Keys → Speech model → Try it → Done.
internal sealed class Onboarding : Form
{
    private const int Content = 500;
    private readonly VoiceTray voice;
    private readonly RailPanel rail;
    private readonly Panel body = new() { Dock = DockStyle.Fill };
    private readonly Panel footer = new() { Dock = DockStyle.Bottom, Height = 68 };
    private readonly BrandButton back, skip, next;
    private Step step;
    private Microphone? micTest;
    private bool heard;
    private bool tried;
    private bool keysTested;
    private Label? modelStatus;
    private ProgressLine? modelBar;

    internal Onboarding(VoiceTray voice, int stepIndex)
    {
        this.voice = voice;
        Text = "Sunday Voice";
        Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
        AutoScaleMode = AutoScaleMode.Dpi;
        AutoScaleDimensions = new SizeF(96, 96);
        Font = Theme.Body(10f);
        BackColor = Theme.Ground;
        ForeColor = Theme.Text;
        ClientSize = new Size(800, 640);
        MinimumSize = new Size(760, 600);
        MaximizeBox = false;
        StartPosition = FormStartPosition.CenterScreen;
        rail = new RailPanel { Dock = DockStyle.Left, Width = 196 };
        back = new BrandButton(Get("ob.back"), ButtonKind.Ghost, (_, _) => Go(-1));
        skip = new BrandButton(Get("ob.skip"), ButtonKind.Ghost, (_, _) => Go(1));
        next = new BrandButton(Get("ob.continue"), ButtonKind.Primary, (_, _) => Primary());
        footer.BackColor = Theme.Ground;
        footer.Controls.AddRange([back, skip, next]);
        footer.Paint += (_, e) => { using var pen = new Pen(Theme.Rule); e.Graphics.DrawLine(pen, 0, 0, footer.Width, 0); };
        footer.Layout += (_, _) => LayoutFooter();
        var right = new Panel { Dock = DockStyle.Fill };
        right.Controls.Add(body);
        right.Controls.Add(footer);
        Controls.Add(right);
        Controls.Add(rail);
        AcceptButton = null;
        KeyPreview = true;
        KeyDown += (_, e) => { if (e.KeyCode == Keys.Enter && ActiveControl is not TextBox && next.Enabled && next.Visible) { e.Handled = true; Primary(); } };
        HandleCreated += (_, _) => Theme.ApplyWindowChrome(this);
        voice.Changed += OnChanged;
        voice.ModelProgress += OnModel;
        voice.Tested += OnTested;
        FormClosed += (_, _) =>
        {
            voice.Changed -= OnChanged;
            voice.ModelProgress -= OnModel;
            voice.Tested -= OnTested;
            StopMic();
        };
        var steps = Steps();
        step = steps[Math.Clamp(stepIndex, 0, steps.Count - 1)];
        Render();
    }

    internal int StepIndex => Math.Max(0, Steps().IndexOf(step));

    private List<Step> Steps()
    {
        var steps = new List<Step> { Step.Start };
        if (voice.SignedIn && voice.Account is { CanDictate: false, Agreement.Required: false }) steps.Add(Step.Pro);
        steps.AddRange([Step.Mic, Step.Keys]);
        if (!voice.InCloud) steps.Add(Step.Model);
        steps.AddRange([Step.Try, Step.Done]);
        return steps;
    }

    private static string StepLabel(Step s) => Get(s switch
    {
        Step.Start => "ob.step.signin", Step.Pro => "ob.step.pro", Step.Mic => "ob.step.mic", Step.Keys => "ob.step.keys",
        Step.Model => "ob.step.localModel", Step.Try => "ob.step.try", _ => "ob.step.done"
    });

    private void OnChanged()
    {
        if (IsDisposed || !IsHandleCreated) return;
        if (step is Step.Start or Step.Pro or Step.Model) BeginInvoke(Render);
        else BeginInvoke(UpdateFooter);
    }

    private void OnModel(int? percent)
    {
        if (modelStatus is null || modelStatus.IsDisposed) return;
        if (voice.ModelReady || percent == -1) { BeginInvoke(Render); return; }
        if (percent is { } p and >= 0)
        {
            modelBar!.Value = p / 100f;
            modelStatus.Text = p >= 94 ? Get("ob.localModel.preparing") : Format("ob.localModel.downloading", p);
        }
    }

    private void OnTested() { keysTested = true; if (step == Step.Keys) UpdateFooter(); }

    private void Go(int delta)
    {
        var steps = Steps();
        int index = steps.IndexOf(step);
        if (index < 0) index = 0;
        step = steps[Math.Clamp(index + delta, 0, steps.Count - 1)];
        Render();
    }

    private void Primary()
    {
        switch (step)
        {
            case Step.Start when !voice.SignedIn:
                voice.SetMode(false);
                _ = voice.DownloadAsync();
                Go(1);
                break;
            case Step.Done:
                voice.FinishOnboarding();
                break;
            default:
                Go(1);
                break;
        }
    }

    private void Render()
    {
        SuspendLayout();
        StopMic();
        modelStatus = null;
        modelBar = null;
        var steps = Steps();
        if (!steps.Contains(step)) step = steps.LastOrDefault(s => s < step);
        rail.Set(steps.Select(StepLabel).ToArray(), steps.IndexOf(step));
        var old = body.Controls.Cast<Control>().ToList();
        body.Controls.Clear();
        foreach (var control in old) control.Dispose();
        var column = Ui.Scroll(new Padding(36, 32, 24, 20));
        switch (step)
        {
            case Step.Start: StartStep(column); break;
            case Step.Pro: ProStep(column); break;
            case Step.Mic: MicStep(column); break;
            case Step.Keys: KeysStep(column); break;
            case Step.Model: ModelStep(column); break;
            case Step.Try: TryStep(column); break;
            default: DoneStep(column); break;
        }
        body.Controls.Add(column);
        UpdateFooter();
        ResumeLayout(true);
    }

    private void UpdateFooter()
    {
        var steps = Steps();
        bool first = step == steps[0], last = step == Step.Done;
        back.Visible = !first && !last;
        bool goalMet = step switch { Step.Mic => heard, Step.Keys => keysTested, Step.Model => voice.ModelReady, Step.Try => tried, _ => true };
        skip.Visible = step is Step.Mic or Step.Keys or Step.Model or Step.Try && !goalMet;
        next.Text = step switch
        {
            Step.Start when !voice.SignedIn => Get("ob.welcome.startLocal"),
            Step.Done => Format("ob.done.finish", "Sunday Voice"),
            _ => Get("ob.continue")
        };
        next.Enabled = !(step == Step.Start && voice.SigningIn);
        LayoutFooter();
    }

    private void LayoutFooter()
    {
        int y = (footer.Height - next.Height) / 2;
        back.Location = new Point(28, (footer.Height - back.Height) / 2);
        next.Location = new Point(footer.Width - 28 - next.Width, y);
        skip.Location = new Point(next.Left - 12 - skip.Width, (footer.Height - skip.Height) / 2);
    }

    // Steps ---------------------------------------------------------------------------------

    private void StartStep(FlowLayoutPanel column)
    {
        var languages = new Segmented(["한국어", "English"], Korean ? 0 : 1, 86);
        languages.AccessibleName = Get("settings.language.title");
        languages.Picked += index => BeginInvoke(() => voice.ChangeLanguage(index == 0 ? "ko" : "en"));
        languages.Margin = new Padding(Content - languages.Width, 0, 0, 4);
        column.Controls.Add(languages);
        column.Controls.Add(Ui.Title(Get("ob.welcome.title"), Content));
        column.Controls.Add(Ui.Body(Get("ob.welcome.body"), Content));
        if (voice.SignedIn && voice.Account is { } account)
        {
            var signed = new Card(Content, proof: true);
            signed.Controls.Add(Ui.CardTitle(Format("ob.welcome.signedIn", account.Identity.Email), Content - 38));
            if (account.CanDictate) signed.Controls.Add(Ui.Small("✓  " + Get("ob.pro.ready"), Content - 38, Theme.Approval, 10f));
            column.Controls.Add(signed);
        }
        else
        {
            var local = new Card(Content, proof: true);
            local.Controls.Add(Ui.Row(Ui.CardTitle(Get("ob.welcome.local.title"), Content - 200), new Chip(Get("ob.welcome.local.badge"), true)));
            local.Controls.Add(Ui.Small(Get("ob.welcome.local.body"), Content - 38, size: 9.5f));
            column.Controls.Add(local);
            column.Controls.Add(Cards.ProSignIn(voice, Content));
        }
        column.Controls.Add(Ui.Small(Get("ob.welcome.fine"), Content, size: 9f));
    }

    private void ProStep(FlowLayoutPanel column)
    {
        column.Controls.Add(Ui.Title(Get("ob.pro.title"), Content));
        column.Controls.Add(Ui.Body(Get("ob.pro.body"), Content));
        if (voice.Account is not null) column.Controls.Add(Cards.Subscription(voice, Content));
        column.Controls.Add(new BrandButton(Get("ob.pro.useLocal"), ButtonKind.Ghost, (_, _) =>
        {
            voice.SetMode(false);
            _ = voice.DownloadAsync();
            Go(1);
        }));
        column.Controls.Add(Ui.Small(Get("billing.freeLocalReadyNote"), Content, size: 9f));
    }

    private void MicStep(FlowLayoutPanel column)
    {
        column.Controls.Add(Ui.Title(Get("ob.mic.title"), Content));
        column.Controls.Add(Ui.Body(Get("ob.mic.body"), Content));
        var card = new Card(460, proof: heard);
        var bars = new LevelBars();
        var line = Ui.Status(420);
        Ui.SetStatus(line, Get(heard ? "ob.mic.heard" : "ob.mic.quiet"), heard);
        card.Controls.Add(bars);
        card.Controls.Add(line);
        string[] devices = Microphone.DeviceNames();
        var picker = Ui.Picker([Get("settings.mic.default"), .. devices], voice.MicrophoneIndex() + 1, 320);
        picker.AccessibleName = Get("ob.perm.mic.title");
        picker.SelectedIndexChanged += (_, _) =>
        {
            voice.SetMicrophone(picker.SelectedIndex <= 0 ? null : devices[picker.SelectedIndex - 1]);
            StartMic(bars, line, card);
        };
        card.Controls.Add(picker);
        card.Controls.Add(Ui.Row(
            new BrandButton(Get("ob.mic.soundSettings"), ButtonKind.Link, (_, _) => Cloud.OpenBrowser("ms-settings:sound")),
            new BrandButton(Get("MicSettings"), ButtonKind.Link, (_, _) => Cloud.OpenBrowser("ms-settings:privacy-microphone"))));
        column.Controls.Add(card);
        StartMic(bars, line, card);
    }

    private void StartMic(LevelBars bars, Label line, Card card)
    {
        StopMic();
        var mic = new Microphone(voice.MicrophoneIndex());
        float smoothed = 0;
        mic.Level += level =>
        {
            if (IsDisposed || !IsHandleCreated) return;
            BeginInvoke(() =>
            {
                if (bars.IsDisposed) return;
                smoothed = Math.Max(level, smoothed * 0.8f);
                bars.Level = smoothed;
                if (smoothed > 0.15f && !heard)
                {
                    heard = true;
                    Ui.SetStatus(line, Get("ob.mic.heard"), true);
                    card.Proof = true;
                    UpdateFooter();
                }
            });
        };
        try { mic.Start(); micTest = mic; }
        catch (Exception error) when (error is NAudio.MmException or InvalidOperationException)
        {
            mic.Dispose();
            Ui.SetStatus(line, Get("MicFailed"), false);
        }
    }

    private void StopMic()
    {
        if (micTest is not { } mic) return;
        micTest = null;
        try { mic.Stop(); } catch (NAudio.MmException) { }
        _ = mic.Completion.ContinueWith(_ => mic.Dispose(), TaskScheduler.Default);
    }

    private void KeysStep(FlowLayoutPanel column)
    {
        column.Controls.Add(Ui.Title(Get("keys.title.onboarding"), Content));
        column.Controls.Add(Ui.Body(Get("keys.body.onboarding"), Content));
        if (voice.Hooks is null) column.Controls.Add(Ui.Small(Get("HookFailed"), Content, Theme.Text));
        column.Controls.Add(new KeysPanel(voice, Content, onboarding: true));
    }

    private void ModelStep(FlowLayoutPanel column)
    {
        column.Controls.Add(Ui.Title(Get("ob.localModel.title"), Content));
        column.Controls.Add(Ui.Body(Get("ob.localModel.body"), Content));
        bool ready = voice.ModelReady;
        var card = new Card(Content, proof: ready);
        card.Controls.Add(Ui.CardTitle(Get(ready ? "ob.localModel.readyTitle" : "ob.localModel.cardTitle"), Content - 38));
        card.Controls.Add(Ui.Small(Get(ready ? "ob.localModel.readyBody" : "ob.localModel.cardBody"), Content - 38, size: 9.5f));
        if (!ready)
        {
            if (voice.ModelDownloading)
            {
                modelBar = new ProgressLine { Width = Content - 38, Value = (voice.ModelPercent ?? 0) / 100f };
                modelStatus = Ui.Small(Format("ob.localModel.downloading", voice.ModelPercent ?? 0), Content - 38, Theme.Text, 9.5f);
                card.Controls.Add(modelBar);
                card.Controls.Add(modelStatus);
            }
            else
            {
                bool failed = voice.ModelPercent == -1;
                if (failed) card.Controls.Add(Ui.Small("!  " + Get("ob.localModel.failed"), Content - 38, Theme.Text, 9.5f));
                card.Controls.Add(new BrandButton(Get(failed ? "ob.localModel.retry" : "ob.localModel.download"), ButtonKind.Primary, async (_, _) => await voice.DownloadAsync()));
            }
        }
        column.Controls.Add(card);
    }

    private void TryStep(FlowLayoutPanel column)
    {
        column.Controls.Add(Ui.Title(Get("ob.try.title"), Content));
        bool localMissing = !voice.InCloud && !voice.ModelReady;
        column.Controls.Add(Ui.Body(Get(voice.InCloud ? "ob.try.body" : "ob.try.body.local"), Content));
        if (localMissing)
        {
            var banner = new Card(Content);
            banner.Controls.Add(Ui.Small(Get("ob.localModel.tryBanner"), Content - 38, Theme.Text, 10f));
            banner.Controls.Add(new BrandButton(Get("ob.localModel.tryDownload"), ButtonKind.Ghost, async (_, _) => await voice.DownloadAsync()));
            column.Controls.Add(banner);
        }
        var box = new TryBox(Content, localMissing ? 110 : 150);
        var result = Ui.Status(Content);
        var fallback = Ui.Small(Get("ob.try.fallback"), Content, size: 9.5f);
        var openKeys = new BrandButton(Get("ob.try.openKeys"), ButtonKind.Link, (_, _) => { step = Step.Keys; Render(); });
        box.Input.TextChanged += (_, _) =>
        {
            if (box.Input.TextLength == 0 || tried) return;
            tried = true;
            Ui.SetStatus(result, Get("ob.try.success"), true);
            fallback.Visible = openKeys.Visible = false;
            UpdateFooter();
        };
        column.Controls.Add(box);
        if (tried) Ui.SetStatus(result, Get("ob.try.success"), true);
        fallback.Visible = openKeys.Visible = !tried;
        column.Controls.Add(result);
        column.Controls.Add(Ui.Section(Get("ob.try.keysLabel")));
        foreach (var action in voice.IsPro ? new[] { VoiceAction.Dictate, VoiceAction.English } : [VoiceAction.Dictate])
        {
            if (voice.Settings.Get(action, false) is not { } shortcut) continue;
            var caps = new KeyCaps();
            caps.Set(Get("keys.hold"), shortcut.Caps());
            var name = Ui.Small("→  " + Get(action == VoiceAction.Dictate ? "mode.dictate.name" : "mode.english.name"), 240, Theme.Text, 10f);
            name.Margin = new Padding(4, 8, 0, 0);
            column.Controls.Add(Ui.Row(caps, name));
        }
        column.Controls.Add(fallback);
        column.Controls.Add(openKeys);
        BeginInvoke(() => { if (!box.IsDisposed) box.Input.Focus(); });
    }

    private void DoneStep(FlowLayoutPanel column)
    {
        column.Controls.Add(Ui.Title(Get("ob.done.title"), Content));
        column.Controls.Add(Ui.Body(Get("ob.done.body"), Content));
        var cheat = new List<string>();
        if (voice.Settings.Get(VoiceAction.Dictate, false) is { } d) cheat.Add($"{d.Display} → {Get("mode.dictate.name")}");
        if (voice.Settings.Get(VoiceAction.English, false) is { } e) cheat.Add($"{e.Display} → {Get("mode.english.name")} ({Get("badge.proOnly")})");
        column.Controls.Add(Ui.Small(string.Join("  ·  ", cheat), Content, Theme.Text, 9.5f));
        column.Controls.Add(Ui.Section(Get("ob.done.optionalSection")));
        column.Controls.Add(Cards.Stats(voice, Content, compact: true));
        column.Controls.Add(Cards.ProductUpdates(voice, Content));
    }

    // Pieces --------------------------------------------------------------------------------

    private sealed class TryBox : Panel
    {
        internal TextBox Input { get; }

        internal TryBox(int width, int height)
        {
            Size = new Size(width, height);
            Margin = new Padding(0, 4, 0, 8);
            Padding = new Padding(14, 12, 14, 12);
            DoubleBuffered = true;
            BackColor = Theme.Ground;
            Input = new TextBox
            {
                Multiline = true, BorderStyle = BorderStyle.None, Dock = DockStyle.Fill, Font = Theme.Body(12f),
                BackColor = Theme.Panel, ForeColor = Theme.Text, AccessibleName = Get("ob.try.placeholder")
            };
            var placeholder = new Label
            {
                Text = Get("ob.try.placeholder"), AutoSize = true, Font = Theme.Body(12f), ForeColor = Theme.Muted, BackColor = Theme.Panel,
                Location = new Point(2, 0), UseMnemonic = false
            };
            placeholder.Click += (_, _) => Input.Focus();
            Input.Controls.Add(placeholder);
            Input.TextChanged += (_, _) => placeholder.Visible = Input.TextLength == 0;
            Controls.Add(Input);
        }

        protected override void OnPaintBackground(PaintEventArgs e)
        {
            using (var ground = new SolidBrush(Theme.Ground)) e.Graphics.FillRectangle(ground, ClientRectangle);
            Theme.Smooth(e.Graphics);
            using var path = Theme.Round(new RectangleF(1, 1, Width - 3, Height - 3), 12);
            using var fill = new SolidBrush(Theme.Panel);
            e.Graphics.FillPath(fill, path);
            using var pen = new Pen(Theme.Structure, 1.5f);
            e.Graphics.DrawPath(pen, path);
        }
    }

    private sealed class ProgressLine : Control
    {
        private float value;
        internal float Value { get => value; set { this.value = Math.Clamp(value, 0, 1); Invalidate(); } }

        internal ProgressLine()
        {
            Height = 8;
            Margin = new Padding(0, 10, 0, 6);
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.SupportsTransparentBackColor, true);
            BackColor = Color.Transparent;
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Theme.Smooth(e.Graphics);
            using var track = Theme.Round(new RectangleF(0, 0, Width - 1, Height - 1), 4);
            using var trackBrush = new SolidBrush(Theme.Well);
            e.Graphics.FillPath(trackBrush, track);
            if (value <= 0) return;
            using var bar = Theme.Round(new RectangleF(0, 0, Math.Max(Height, (Width - 1) * value), Height - 1), 4);
            using var barBrush = new SolidBrush(Theme.Approval);
            e.Graphics.FillPath(barBrush, bar);
        }
    }

    /// Left step rail with numbered circles, like the Mac onboarding.
    private sealed class RailPanel : Panel
    {
        private string[] steps = [];
        private int current;

        internal RailPanel()
        {
            DoubleBuffered = true;
            ResizeRedraw = true;
            BackColor = Theme.Rail;
        }

        internal void Set(string[] labels, int index)
        {
            steps = labels;
            current = index;
            Invalidate();
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            var g = e.Graphics;
            Theme.Smooth(g);
            using (var pen = new Pen(Theme.Rule)) g.DrawLine(pen, Width - 1, 0, Width - 1, Height);
            TextRenderer.DrawText(g, "Sunday Voice", Theme.Display(14f), new Point(20, 28), Theme.Text);
            string setup = Get("ob.rail.setup");
            TextRenderer.DrawText(g, Korean ? setup : setup.ToUpperInvariant(), Theme.Label(7.8f), new Point(21, 58), Theme.Muted);
            for (int i = 0; i < steps.Length; i++)
            {
                int y = 92 + i * 38;
                var circle = new RectangleF(20, y, 20, 20);
                if (i < current)
                {
                    using var fill = new SolidBrush(Theme.Approval);
                    g.FillEllipse(fill, circle);
                    using var check = new Pen(Color.White, 1.8f) { StartCap = System.Drawing.Drawing2D.LineCap.Round, EndCap = System.Drawing.Drawing2D.LineCap.Round };
                    g.DrawLines(check, [new PointF(25.5f, y + 10.5f), new PointF(28.5f, y + 13.5f), new PointF(34.5f, y + 7)]);
                }
                else if (i == current)
                {
                    using var fill = new SolidBrush(Theme.Structure);
                    g.FillEllipse(fill, circle);
                    TextRenderer.DrawText(g, (i + 1).ToString(), Theme.Body(8.5f, true), Rectangle.Round(circle), Theme.OnStructure,
                        TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter);
                }
                else
                {
                    using var pen = new Pen(Theme.Rule, 1.5f);
                    g.DrawEllipse(pen, circle);
                    TextRenderer.DrawText(g, (i + 1).ToString(), Theme.Body(8.5f), Rectangle.Round(circle), Theme.Muted,
                        TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter);
                }
                TextRenderer.DrawText(g, steps[i], Theme.Body(10f, i == current), new Rectangle(50, y - 2, Width - 56, 24),
                    i <= current ? Theme.Text : Theme.Muted, TextFormatFlags.VerticalCenter | TextFormatFlags.Left | TextFormatFlags.EndEllipsis);
            }
            string by = Get("byline");
            TextRenderer.DrawText(g, by, Theme.Label(7.5f), new Point(21, Height - 62), Theme.Muted);
            TextRenderer.DrawText(g, "Sundayable", Theme.Display(11f), new Point(20, Height - 44), Theme.Text);
        }
    }
}
