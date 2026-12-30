using static SundayVoice.Strings;

namespace SundayVoice;

/// Settings: sidebar with Account, Keys and General, like the Mac SettingsView.
internal sealed class SettingsWindow : Form
{
    private const int Section = 540;
    private static readonly string[] Panes = ["settings.overview", "settings.account", "settings.keys", "settings.general"];
    private readonly VoiceTray voice;
    private readonly Panel sidebar = new() { Dock = DockStyle.Left, Width = 200 };
    private readonly Panel content = new() { Dock = DockStyle.Fill };
    private readonly List<NavItem> nav = [];
    private int pane;
    private Label? modelLine;
    private Label? cohereProgressLine;
    private BrandButton? updateButton;
    private Label? notice;

    internal SettingsWindow(VoiceTray voice, int pane)
    {
        this.voice = voice;
        this.pane = pane;
        Text = Get("menu.settings").TrimEnd('…', '.');
        Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
        AutoScaleMode = AutoScaleMode.Dpi;
        AutoScaleDimensions = new SizeF(96, 96);
        Font = Theme.Body(10f);
        BackColor = Theme.Ground;
        ForeColor = Theme.Text;
        ClientSize = new Size(840, 640);
        MinimumSize = new Size(760, 520);
        StartPosition = FormStartPosition.CenterScreen;
        sidebar.BackColor = Theme.Rail;
        sidebar.Paint += (_, e) => { using var pen = new Pen(Theme.Rule); e.Graphics.DrawLine(pen, sidebar.Width - 1, 0, sidebar.Width - 1, sidebar.Height); };
        BuildSidebar();
        Controls.Add(content);
        Controls.Add(sidebar);
        HandleCreated += (_, _) => Theme.ApplyWindowChrome(this);
        voice.Changed += OnChanged;
        voice.ModelProgress += OnModel;
        voice.UpdateProgress += OnUpdateProgress;
        voice.Notice += OnNotice;
        FormClosed += (_, _) => { voice.Changed -= OnChanged; voice.ModelProgress -= OnModel; voice.UpdateProgress -= OnUpdateProgress; voice.Notice -= OnNotice; };
        Render();
    }

    internal int Pane
    {
        get => pane;
        set { if (pane == value) return; pane = value; Render(); }
    }

    private void OnChanged()
    {
        if (IsDisposed || !IsHandleCreated) return;
        // Avoid rebuilding the Keys page while the user is recording a shortcut.
        if (pane == 2 && voice.Hooks?.Capturing == true) return;
        BeginInvoke(Render);
    }

    private void OnModel(int? percent)
    {
        if (modelLine is not null && !modelLine.IsDisposed) modelLine.Text = ModelText();
        if (cohereProgressLine is not null && !cohereProgressLine.IsDisposed && voice.CohereDownloading)
            cohereProgressLine.Text = Format("model.cohere.downloading", Math.Max(0, voice.CoherePercent ?? 0));
    }

    private void OnUpdateProgress(int? percent)
    {
        if (IsDisposed || !IsHandleCreated) return;
        BeginInvoke(() =>
        {
            if (updateButton is null || updateButton.IsDisposed) return;
            if (voice.UpdateDownloading)
            {
                updateButton.Enabled = false;
                updateButton.Text = Format("update.banner.downloading", Math.Max(0, percent ?? 0));
            }
            else
            {
                updateButton.Enabled = true;
                updateButton.Text = Get("update.banner.action");
            }
        });
    }

    private void OnNotice(string text, bool alert)
    {
        if (notice is null || notice.IsDisposed) return;
        Ui.SetStatus(notice, text, !alert);
    }

    private void BuildSidebar()
    {
        var name = new Label { Text = "Sunday Voice", Font = Theme.Display(14f), ForeColor = Theme.Text, AutoSize = true, Location = new Point(18, 26), BackColor = Color.Transparent };
        sidebar.Controls.Add(name);
        for (int i = 0; i < Panes.Length; i++)
        {
            int index = i;
            var item = new NavItem(Get(Panes[i]), i switch { 0 => "◎", 1 => "◯", 2 => "⌨", _ => "⚙" }) { Location = new Point(10, 76 + i * 40), Width = 180 };
            item.Click += (_, _) => Pane = index;
            nav.Add(item);
            sidebar.Controls.Add(item);
        }
        var by = new Label
        {
            Text = Get("byline"), Font = Theme.Label(7.5f), ForeColor = Theme.Muted, AutoSize = true, BackColor = Color.Transparent,
            Anchor = AnchorStyles.Left | AnchorStyles.Bottom
        };
        var mark = new Label
        {
            Text = "Sundayable", Font = Theme.Display(11f), ForeColor = Theme.Text, AutoSize = true, BackColor = Color.Transparent,
            Anchor = AnchorStyles.Left | AnchorStyles.Bottom
        };
        sidebar.Controls.Add(by);
        sidebar.Controls.Add(mark);
        sidebar.Layout += (_, _) =>
        {
            mark.Location = new Point(18, sidebar.ClientSize.Height - mark.Height - 18);
            by.Location = new Point(19, mark.Top - by.Height - 2);
        };
    }

    private void Render()
    {
        SuspendLayout();
        for (int i = 0; i < nav.Count; i++) nav[i].Selected = i == pane;
        var old = content.Controls.Cast<Control>().ToList();
        content.Controls.Clear();
        foreach (var control in old) control.Dispose();
        modelLine = null;
        cohereProgressLine = null;
        updateButton = null;
        var column = Ui.Scroll(new Padding(32, 28, 24, 28));
        notice = Ui.Status(Section);
        RenderUpdateBanner(column);
        switch (pane)
        {
            case 0: Overview(column); break;
            case 1: Account(column); break;
            case 2: Keys(column); break;
            default: General(column); break;
        }
        column.Controls.Add(notice);
        content.Controls.Add(column);
        ResumeLayout(true);
    }

    private void RenderUpdateBanner(FlowLayoutPanel column)
    {
        if (voice.AvailableUpdateVersion is not { } version) return;
        var card = new Card(Section, proof: true) { Margin = new Padding(0, 0, 0, 14) };
        int inner = Section - 38;
        card.Controls.Add(Ui.Row(
            Ui.CardTitle(Format("update.banner.title", version), inner - 110),
            new Chip(Get("update.banner.badge"), true)));
        card.Controls.Add(Ui.Small(Get("update.banner.body"), inner, size: 9.5f));
        updateButton = new BrandButton(
            voice.UpdateDownloading
                ? Format("update.banner.downloading", Math.Max(0, voice.UpdateDownloadPercent ?? 0))
                : Get("update.banner.action"),
            ButtonKind.Primary,
            async (_, _) => await voice.StartUpdateAsync())
        {
            Enabled = !voice.UpdateDownloading
        };
        var actions = Ui.Row(
            updateButton,
            new BrandButton(Get("hud.button.whatsNew"), ButtonKind.Link, (_, _) =>
                Cloud.OpenBrowser(voice.AvailableUpdateWhatsNewUrl ?? UpdateChecker.WhatsNewUrl(version, Korean))));
        card.Controls.Add(actions);
        column.Controls.Add(card);
    }

    private void Overview(FlowLayoutPanel column)
    {
        column.Controls.Add(Ui.Title(Get("settings.overview"), Section));
        column.Controls.Add(Ui.Body(Get("settings.overview.body"), Section));
        column.Controls.Add(Cards.Summary(voice, Section, index => Pane = index));
        column.Controls.Add(new Label
        {
            Text = Format("settings.version", Settings.VersionText), Font = Theme.Label(8f), ForeColor = Theme.Muted, AutoSize = true,
            Margin = new Padding(0, 10, 0, 0), UseMnemonic = false
        });
    }

    private void Account(FlowLayoutPanel column)
    {
        column.Controls.Add(Ui.Title(Get("settings.account"), Section));
        column.Controls.Add(Ui.Body(Get("settings.account.body"), Section));
        if (voice.SignedIn && voice.Account is { } account)
        {
            var who = new Card(Section);
            who.Controls.Add(Ui.CardTitle(account.Identity.Email, Section - 34));
            who.Controls.Add(new BrandButton(Get("menu.signOut"), ButtonKind.Ghost, async (_, _) => await voice.SignOutAsync()) { Enabled = !voice.AccountBusy });
            column.Controls.Add(who);
            column.Controls.Add(Cards.Subscription(voice, Section));
        }
        else
        {
            var local = new Card(Section, proof: true);
            local.Controls.Add(Ui.Row(Ui.CardTitle(Get("settings.account.localTitle"), Section - 200), new Chip(Get("ob.welcome.local.badge"), true)));
            local.Controls.Add(Ui.Small(Get("settings.account.localBody"), Section - 38, size: 9.5f));
            column.Controls.Add(local);
            if (voice.SignedIn && voice.AccountBusy) column.Controls.Add(Ui.Small("…", Section));
            column.Controls.Add(Cards.ProSignIn(voice, Section));
        }
        column.Controls.Add(Cards.ProductUpdates(voice, Section));
    }

    private void Keys(FlowLayoutPanel column)
    {
        column.Controls.Add(Ui.Title(Get("keys.title.settings"), Section));
        column.Controls.Add(Ui.Body(Get("keys.body.settings"), Section));
        if (voice.Hooks is null) column.Controls.Add(Ui.Small(Get("HookFailed"), Section, Theme.Text));
        column.Controls.Add(new KeysPanel(voice, Section, onboarding: false));
    }

    private string ModelText() => voice.ModelReady ? Format("mode.general.modelReady", voice.EngineName)
        : voice.ModelPercent is >= 0 and var p && voice.ModelDownloading ? Format("mode.general.downloadingModel", p)
        : voice.ModelPercent == -1 ? Get("ob.localModel.failed") : "";

    private void General(FlowLayoutPanel column)
    {
        column.Controls.Add(Ui.Title(Get("settings.general"), Section));
        column.Controls.Add(Ui.Body(Get("settings.general.body"), Section));

        column.Controls.Add(Ui.Row(Ui.Section(Get("settings.general.sectionMode")), new Chip(Get(voice.InCloud ? "mode.status.proCloud" : "mode.status.freeLocal"), voice.InCloud) { Margin = new Padding(10, 10, 0, 0) }));
        var mode = new Card(Section, proof: !voice.IsPro);
        int inner = Section - 38;
        var picker = new Segmented([Get("mode.picker.local"), Get("mode.picker.pro")], voice.InCloud ? 1 : 0, 170, [false, !voice.IsPro]);
        picker.Picked += async index =>
        {
            if (index == 1 && !voice.IsPro) { await voice.UpgradeAsync(); return; }
            voice.SetMode(index == 1);
        };
        mode.Controls.Add(picker);
        mode.Controls.Add(Ui.Small(Get(!voice.IsPro ? "mode.general.freeLocalNote" : voice.InCloud ? "mode.general.proCloudNote" : "mode.general.proLocalNote"), inner, size: 9.5f));
        if (!voice.IsPro)
        {
            mode.Controls.Add(new BrandButton(Format("billing.upgradeButton", "19"), ButtonKind.Primary, async (_, _) => await voice.UpgradeAsync()));
            if (!voice.SignedIn) mode.Controls.Add(Ui.Small(Get("keys.locked.signInNote"), inner, size: 9f));
        }
        if (!voice.InCloud)
        {
            modelLine = Ui.Small(ModelText(), inner, voice.ModelReady ? Theme.Approval : Theme.Text, 9.5f);
            mode.Controls.Add(modelLine);
            if (!voice.ModelReady && !voice.ModelDownloading)
                mode.Controls.Add(new BrandButton(Get("mode.general.downloadModel"), ButtonKind.Ghost, async (_, _) => await voice.DownloadAsync()));
            if (voice.ModelReady && voice.TurboOffered && !voice.CohereActive)
            {
                var offer = new Card(inner) { Margin = new Padding(0, 6, 0, 4) };
                offer.Controls.Add(Ui.CardTitle(Get("model.turbo.title"), inner - 34));
                offer.Controls.Add(Ui.Small(Get("model.turbo.body"), inner - 34, size: 9.5f));
                if (voice.TurboDownloading)
                    offer.Controls.Add(Ui.Small(Format("model.turbo.downloading", Math.Max(0, voice.TurboPercent ?? 0)), inner - 34, Theme.Text, 9.5f));
                else
                {
                    if (voice.TurboPercent == -1) offer.Controls.Add(Ui.Small("!  " + Get("ob.localModel.failed"), inner - 34, Theme.Text, 9.5f));
                    offer.Controls.Add(new BrandButton(Get("model.turbo.download"), ButtonKind.Ghost, async (_, _) => await voice.DownloadTurboAsync()));
                }
                mode.Controls.Add(offer);
            }
            var cohereCard = new Card(inner) { Margin = new Padding(0, 6, 0, 4) };
            cohereCard.Controls.Add(Ui.Row(Ui.CardTitle(Get("model.cohere.title"), inner - 110), new ModeBadge(Get("model.cohere.badge"), false)));
            cohereCard.Controls.Add(Ui.Small(Get("model.cohere.body"), inner - 34, size: 9.5f));
            if (voice.CohereReady)
            {
                cohereCard.Controls.Add(Ui.ToggleRow(Get("model.cohere.toggle"), Get("model.cohere.toggleNote"), voice.CohereEnabled, inner - 34, voice.SetLocalEngine));
            }
            else if (voice.CohereDownloading)
            {
                cohereProgressLine = Ui.Small(Format("model.cohere.downloading", Math.Max(0, voice.CoherePercent ?? 0)), inner - 34, Theme.Text, 9.5f);
                cohereCard.Controls.Add(cohereProgressLine);
            }
            else
            {
                if (voice.CoherePercent == -1) cohereCard.Controls.Add(Ui.Small("!  " + Get("ob.localModel.failed"), inner - 34, Theme.Text, 9.5f));
                cohereCard.Controls.Add(new BrandButton(Format("model.cohere.download", voice.CohereDownloadMb), ButtonKind.Ghost, async (_, _) => await voice.DownloadCohereAsync()));
            }
            mode.Controls.Add(cohereCard);
        }
        column.Controls.Add(mode);

        column.Controls.Add(Ui.Section(Get("ob.perm.mic.title")));
        var mic = new Card(Section);
        string[] devices = Microphone.DeviceNames();
        var micPicker = Ui.Picker([Get("settings.mic.default"), .. devices], voice.MicrophoneIndex() + 1, 320);
        micPicker.AccessibleName = Get("ob.perm.mic.title");
        micPicker.SelectedIndexChanged += (_, _) => voice.SetMicrophone(micPicker.SelectedIndex <= 0 ? null : devices[micPicker.SelectedIndex - 1]);
        mic.Controls.Add(micPicker);
        mic.Controls.Add(Ui.Small(Get("ob.perm.mic.why"), inner, size: 9f));
        mic.Controls.Add(Ui.Row(
            new BrandButton(Get("MicSettings"), ButtonKind.Link, (_, _) => Cloud.OpenBrowser("ms-settings:privacy-microphone")),
            new BrandButton(Get("ob.mic.soundSettings"), ButtonKind.Link, (_, _) => Cloud.OpenBrowser("ms-settings:sound"))));
        column.Controls.Add(mic);

        column.Controls.Add(Ui.Row(Ui.Section(Get("settings.general.sectionApp")), new ModeBadge(Get("badge.freeAndPro"), false) { Margin = new Padding(10, 11, 0, 0) }));
        var app = new Card(Section);
        app.Controls.Add(Ui.ToggleRow(Get("settings.openAtLogin"), null, voice.OpenAtLogin, inner, value => voice.OpenAtLogin = value));
        app.Controls.Add(Ui.ToggleRow(Get("settings.keepOnClipboard"), null, voice.Settings.KeepOnClipboard, inner, voice.SetKeepOnClipboard));
        app.Controls.Add(Ui.Divider(inner));
        var languages = new[] { "system", "ko", "en" };
        var language = Ui.Picker([Get("menu.language.system"), "한국어", "English"], Math.Max(0, Array.IndexOf(languages, voice.Settings.Language)), 200);
        language.AccessibleName = Get("settings.language.title");
        language.SelectedIndexChanged += (_, _) => BeginInvoke(() => voice.ChangeLanguage(languages[language.SelectedIndex]));
        var languageLabel = Ui.Small(Get("settings.language.title"), 200, Theme.Text, 10.5f);
        languageLabel.Margin = new Padding(0, 9, 16, 0);
        languageLabel.MinimumSize = new Size(180, 0);
        app.Controls.Add(Ui.Row(languageLabel, language));
        app.Controls.Add(Ui.Small(Get("settings.language.note"), inner, size: 9f));
        column.Controls.Add(app);

        column.Controls.Add(Ui.Section(Get("stats.sectionTitle")));
        column.Controls.Add(Cards.Stats(voice, Section, compact: false));
        column.Controls.Add(new BrandButton(Get("menu.feedback"), ButtonKind.Ghost, (_, _) => voice.OpenFeedback()) { Margin = new Padding(0, 6, 0, 8) });

        column.Controls.Add(Ui.Section(Get("settings.sectionUpdates")));
        var updates = new Card(Section);
        updates.Controls.Add(Ui.ToggleRow(Get("settings.betaUpdates.title"), Get("settings.betaUpdates.body"), voice.Settings.NormalizedChannel == "beta", inner, voice.SetUpdateChannel));
        updates.Controls.Add(Ui.Divider(inner));
        var result = Ui.Status(inner);
        BrandButton? check = null;
        check = new BrandButton(Get("menu.updates"), ButtonKind.Ghost, async (_, _) =>
        {
            check!.Enabled = false;
            string message = await voice.CheckUpdatesAsync(this);
            if (!check.IsDisposed) { check.Enabled = true; Ui.SetStatus(result, message, message == Get("UpToDate")); }
        });
        updates.Controls.Add(check);
        updates.Controls.Add(result);
        updates.Controls.Add(Ui.Small(Get("settings.updates.manual"), inner, size: 9f));
        column.Controls.Add(updates);

        column.Controls.Add(new Label
        {
            Text = Format("settings.version", Settings.VersionText), Font = Theme.Label(8f), ForeColor = Theme.Muted, AutoSize = true,
            Margin = new Padding(0, 10, 0, 0), UseMnemonic = false
        });
    }

    /// Sidebar row: icon + label, Ink fill when selected.
    private sealed class NavItem : Control
    {
        private readonly string glyph;
        private bool selected, hover;
        internal bool Selected { get => selected; set { selected = value; Invalidate(); } }

        internal NavItem(string text, string glyph)
        {
            Text = text;
            this.glyph = glyph;
            Height = 34;
            Font = Theme.Body(10.5f);
            Cursor = Cursors.Hand;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.SupportsTransparentBackColor, true);
            BackColor = Color.Transparent;
            AccessibleRole = AccessibleRole.PageTab;
            AccessibleName = text;
        }

        protected override void OnMouseEnter(EventArgs e) { hover = true; Invalidate(); base.OnMouseEnter(e); }
        protected override void OnMouseLeave(EventArgs e) { hover = false; Invalidate(); base.OnMouseLeave(e); }

        protected override void OnPaint(PaintEventArgs e)
        {
            var g = e.Graphics;
            Theme.Smooth(g);
            if (selected || hover)
            {
                using var path = Theme.Round(new RectangleF(0, 0, Width - 1, Height - 1), 8);
                using var fill = new SolidBrush(selected ? Theme.Structure : Theme.Alpha(Theme.Structure, 0.06));
                g.FillPath(fill, path);
            }
            Color text = selected ? Theme.OnStructure : Theme.Text;
            TextRenderer.DrawText(g, glyph, Theme.Body(10f), new Rectangle(8, 0, 22, Height), text, TextFormatFlags.VerticalCenter | TextFormatFlags.HorizontalCenter);
            TextRenderer.DrawText(g, Text, Font, new Rectangle(36, 0, Width - 40, Height), text, TextFormatFlags.VerticalCenter | TextFormatFlags.Left);
        }
    }
}
