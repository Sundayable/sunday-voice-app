using static SundayVoice.Strings;

namespace SundayVoice;

internal sealed class VoiceWindow : Form
{
    internal Button Model { get; }
    internal Button Copy { get; }
    internal Label Status { get; } = new() { AutoSize = true, Dock = DockStyle.Fill, Padding = new(12, 8, 12, 10) };
    private readonly Button free;
    private readonly Button pro;
    private readonly Button google;
    private readonly Button refresh;
    private readonly Button checkout;
    private readonly Button signOut;
    private readonly Label mode = new() { AutoSize = true };
    private readonly Label accountInfo = new() { AutoSize = true };
    private readonly TextBox email = new() { Width = 356 };
    private readonly CheckBox consent;
    private readonly Button subscribe;
    private bool subscribing;

    internal VoiceWindow(VoiceTray voice, Settings settings)
    {
        Text = Get("Title");
        Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
        AutoScaleMode = AutoScaleMode.Dpi;
        Font = SystemFonts.MessageBoxFont ?? SystemFonts.DefaultFont;
        ClientSize = new Size(620, 430);
        MinimumSize = new Size(520, 345);
        StartPosition = FormStartPosition.CenterScreen;
        FormClosing += (_, args) =>
        {
            if (args.CloseReason != CloseReason.UserClosing) return;
            args.Cancel = true;
            Hide();
        };

        free = ButtonFor("Free", (_, _) => voice.SetMode(false));
        pro = ButtonFor("Pro", (_, _) => voice.SetMode(true));
        Model = ButtonFor("Download", async (_, _) => await voice.DownloadAsync());
        Copy = ButtonFor("CopyLast", (_, _) => voice.CopyLast());
        Copy.Enabled = false;
        var side = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, Width = 130 };
        side.Items.AddRange([Get("Off"), Get("Back"), Get("Forward")]);
        side.SelectedIndex = Math.Clamp(settings.MouseButton, 0, 2);
        side.SelectedIndexChanged += (_, _) => voice.SetMouse(side.SelectedIndex);

        var sample = new TextBox
        {
            Multiline = true, Width = 440, Height = 70, ScrollBars = ScrollBars.Vertical,
            PlaceholderText = Get("TryHere"), AccessibleName = Get("TryHere")
        };
        var mic = ButtonFor("MicSettings", (_, _) => Cloud.OpenBrowser("ms-settings:privacy-microphone"));
        var updates = ButtonFor("CheckUpdates", async (_, _) => await voice.CheckUpdatesAsync());
        var dictation = Page("DictationTab", mode, Row(free, pro), Model, LabelFor("Guide"),
            Row(LabelFor("SideButton"), side), sample, Row(Copy, mic, updates));

        google = ButtonFor("SignIn", async (_, _) => await voice.SignInAsync());
        refresh = ButtonFor("Refresh", async (_, _) => await voice.RefreshAsync());
        checkout = ButtonFor("Checkout", async (_, _) => await voice.CheckoutAsync());
        signOut = ButtonFor("SignOut", async (_, _) => await voice.SignOutAsync());
        var stats = new CheckBox { Text = Get("ShareStats"), Checked = settings.ShareStats, AutoSize = true };
        stats.CheckedChanged += (_, _) => voice.SetStats(stats.Checked);
        var reset = ButtonFor("ResetStats", (_, _) => voice.ResetStats());

        email.PlaceholderText = Get("Email");
        email.AccessibleName = Get("Email");
        email.MaxLength = 254;
        consent = new CheckBox { Text = Get("UpdatesConsent"), AutoSize = true, MaximumSize = new Size(500, 0) };
        subscribe = ButtonFor("Subscribe", async (_, _) =>
        {
            subscribing = true;
            UpdateSubscribe();
            try { await voice.SubscribeAsync(email.Text.Trim()); }
            finally { subscribing = false; UpdateSubscribe(); }
        });
        email.TextChanged += (_, _) => UpdateSubscribe();
        consent.CheckedChanged += (_, _) => UpdateSubscribe();
        UpdateSubscribe();

        var privacy = new LinkLabel { Text = Get("Privacy"), AutoSize = true };
        privacy.LinkClicked += (_, _) => Cloud.OpenBrowser(Cloud.Origin + (Korean ? "/privacy#ko" : "/privacy"));
        var account = Page("AccountTab", accountInfo, Row(google, refresh, signOut, checkout), stats, LabelFor("StatsDetails"), reset,
            LabelFor("Updates"), email, consent, LabelFor("UpdatesContact"), Row(subscribe, privacy));
        var tabs = new TabControl { Dock = DockStyle.Fill };
        tabs.TabPages.AddRange([dictation, account]);
        var layout = new TableLayoutPanel { Dock = DockStyle.Fill, RowCount = 2, ColumnCount = 1 };
        layout.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        layout.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        layout.Controls.Add(tabs, 0, 0);
        layout.Controls.Add(Status, 0, 1);
        Controls.Add(layout);
        Status.Text = Get("Ready");
    }

    internal void SetMode(bool useCloud, bool signedIn, Account? account, bool checking, bool signingIn, bool dictating, bool modelNeeded)
    {
        mode.Text = Get(useCloud ? "Pro" : "Free");
        free.Enabled = useCloud;
        pro.Enabled = !useCloud && !checking;
        Model.Visible = modelNeeded;
        Model.Enabled = modelNeeded;
        accountInfo.Text = account?.Identity.Email ?? "";
        accountInfo.Visible = account is not null;
        google.Text = Get(signingIn ? "CancelSignIn" : "SignIn");
        google.Visible = signingIn || !signedIn || account?.Agreement.Required == true;
        google.Enabled = signingIn || (!checking && !dictating);
        refresh.Visible = signedIn;
        signOut.Visible = signedIn;
        checkout.Visible = signedIn && account is { CanDictate: false, Agreement.Required: false };
        refresh.Enabled = signOut.Enabled = checkout.Enabled = !checking && !dictating;
    }

    internal void ClearSubscriptionForm()
    {
        consent.Checked = false;
        email.Clear();
    }

    private void UpdateSubscribe()
    {
        email.Enabled = consent.Enabled = !subscribing;
        subscribe.Enabled = !subscribing && consent.Checked && !string.IsNullOrWhiteSpace(email.Text);
    }

    private static Label LabelFor(string key) => new() { Text = Get(key), AutoSize = true, MaximumSize = new Size(502, 0), Margin = new(3, 7, 3, 5) };

    private static Button ButtonFor(string key, EventHandler click)
    {
        var button = new Button { Text = Get(key), AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink };
        button.Click += click;
        return button;
    }

    private static FlowLayoutPanel Row(params Control[] controls)
    {
        var row = new FlowLayoutPanel { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, WrapContents = false, Margin = new(0) };
        row.Controls.AddRange(controls);
        return row;
    }

    private static TabPage Page(string key, params Control[] controls)
    {
        var panel = new FlowLayoutPanel
        {
            Dock = DockStyle.Fill, AutoScroll = true, FlowDirection = FlowDirection.TopDown, WrapContents = false, Padding = new(10)
        };
        panel.Controls.AddRange(controls);
        var page = new TabPage(Get(key));
        page.Controls.Add(panel);
        return page;
    }
}
