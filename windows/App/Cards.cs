using System.Net.Mail;
using static SundayVoice.Strings;

namespace SundayVoice;

/// Cards shared by Settings and onboarding, matching the Mac components of the same name.
internal static class Cards
{
    /// The mouse button assigned to dictation (main or extra slot), if any.
    internal static Shortcut? MouseFor(Settings settings) =>
        settings.Get(VoiceAction.Dictate, true) is { Mouse: > 0 } extra ? extra
        : settings.Get(VoiceAction.Dictate, false) is { Mouse: > 0 } main ? main : null;

    internal static string Hold(Shortcut? shortcut) => shortcut is { } s ? (s.Mouse > 0 ? s.Display : Format("summary.hold", s.Display)) : Get("summary.none");

    /// "How to use it" line: "Hold Ctrl + Win or Mouse side button (Back, X1) while you speak…".
    internal static string HowTo(Settings settings)
    {
        var key = settings.Get(VoiceAction.Dictate, false);
        var extra = settings.Get(VoiceAction.Dictate, true);
        if (key is null && extra is null) return Get("summary.noKey");
        if (key is null || extra is null) return Format("summary.howOne", (key ?? extra)!.Value.Display);
        return Format("summary.howBoth", key.Value.Display, extra.Value.Display);
    }

    internal static IEnumerable<(string Label, string Value, int Pane)> SummaryRows(VoiceTray voice)
    {
        var settings = voice.Settings;
        var key = settings.Get(VoiceAction.Dictate, false);
        yield return (Get("summary.key"), key is { Mouse: 0 } k ? Hold(k) : Get("summary.none"), 2);
        yield return (Get("summary.mouse"), MouseFor(settings)?.Display ?? Get("summary.none"), 2);
        if (settings.Get(VoiceAction.English, false) is { } english)
            yield return (Get("summary.english"), voice.IsPro ? Hold(english) : Get("badge.proOnly"), 2);
        yield return (Get("summary.mode"), Get(voice.InCloud ? "mode.status.proCloud" : "mode.status.freeLocal"), 3);
        yield return (Get("ob.perm.mic.title"), settings.Microphone ?? Get("settings.mic.default"), 3);
        yield return (Get("keys.autoEnter.toggle"), Get(settings.AutoEnterDictate ? "ob.perm.granted" : "summary.off"), 2);
    }

    /// Always-visible summary of the current setup, with Change links when a navigator is given.
    internal static Card Summary(VoiceTray voice, int width, Action<int>? open = null)
    {
        var card = new Card(width, proof: true);
        int inner = width - 38;
        card.Controls.Add(Ui.CardTitle(Get("summary.title"), inner));
        card.Controls.Add(Ui.Small(HowTo(voice.Settings), inner, Theme.Text, 11f));
        card.Controls.Add(Ui.Divider(inner));
        var table = new TableLayoutPanel { ColumnCount = 3, AutoSize = true, Width = inner, BackColor = Color.Transparent, Margin = new Padding(0) };
        table.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 170));
        table.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, inner - 250));
        table.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 80));
        foreach (var (label, value, pane) in SummaryRows(voice))
        {
            var name = Ui.Small(label, 165, Theme.Muted, 9.5f);
            var current = new Label
            {
                Text = value, AutoSize = true, MaximumSize = new Size(inner - 256, 0), Font = Theme.Body(10f, true), ForeColor = Theme.Text,
                Margin = new Padding(0, 2, 0, 6), UseMnemonic = false
            };
            table.Controls.Add(name);
            table.Controls.Add(current);
            if (open is null) table.Controls.Add(new Label { AutoSize = true, Text = "" });
            else table.Controls.Add(new BrandButton(Get("keys.change"), ButtonKind.Link, (_, _) => open(pane)) { Margin = new Padding(0, 0, 0, 4) });
        }
        card.Controls.Add(table);
        return card;
    }

    internal static Card Stats(VoiceTray voice, int width, bool compact)
    {
        var card = new Card(width);
        int inner = width - 34;
        card.Controls.Add(Ui.ToggleRow(Get("stats.toggleTitle"), Get("stats.toggleBody"), voice.Settings.ShareStats, inner, voice.SetStats));
        card.Controls.Add(Ui.Small(Get("stats.neverSent"), inner, size: 9f));
        card.Controls.Add(Ui.Small("✓  " + Get("stats.localHonestNote"), inner, Theme.Approval, 9f));
        if (compact) return card;
        var done = Ui.Small(Get("stats.resetIDDone"), inner, Theme.Approval, 9f);
        done.Visible = false;
        card.Controls.Add(new BrandButton(Get("stats.resetID"), ButtonKind.Ghost, (_, _) => { voice.ResetStats(); done.Visible = true; }));
        card.Controls.Add(done);
        card.Controls.Add(Ui.Row(
            new BrandButton(Get("stats.privacyLink"), ButtonKind.Link, (_, _) => Cloud.OpenBrowser(Cloud.Origin + (Korean ? "/privacy#ko" : "/privacy"))),
            new BrandButton(Get("stats.termsLink"), ButtonKind.Link, (_, _) => Cloud.OpenBrowser(Cloud.Origin + (Korean ? "/terms#ko" : "/terms")))));
        return card;
    }

    internal static Card ProductUpdates(VoiceTray voice, int width)
    {
        var card = new Card(width);
        int inner = width - 34;
        card.Controls.Add(Ui.CardTitle(Get("updates.title"), inner));
        card.Controls.Add(Ui.Small(Get("updates.body"), inner));
        var email = Ui.Input(Get("updates.emailPlaceholder"), Math.Min(300, inner - 140));
        email.MaxLength = 254;
        var consent = Ui.Check(Get("updates.consentCheckbox"), false, inner);
        var result = Ui.Status(inner);
        bool sending = false;
        BrandButton? submit = null;
        void Update()
        {
            bool valid = MailAddress.TryCreate(email.Text.Trim(), out var address) && address.Address == email.Text.Trim() && address.Host.Contains('.');
            submit!.Enabled = !sending && consent.Checked && valid;
            submit.Text = Get(sending ? "updates.submitting" : "updates.submit");
            email.Enabled = consent.Enabled = !sending;
        }
        submit = new BrandButton(Get("updates.submit"), ButtonKind.Ghost, async (_, _) =>
        {
            if (!submit!.Enabled) return;
            sending = true;
            Update();
            bool ok = await voice.SubscribeAsync(email.Text.Trim());
            sending = false;
            if (ok) { email.Clear(); consent.Checked = false; }
            Ui.SetStatus(result, Get(ok ? "updates.subscribed" : "updates.error"), ok);
            Update();
        });
        email.TextChanged += (_, _) => Update();
        consent.CheckedChanged += (_, _) => Update();
        card.Controls.Add(Ui.Row(email, submit));
        card.Controls.Add(consent);
        card.Controls.Add(result);
        card.Controls.Add(Ui.Small(Get("UpdatesContact"), inner, size: 8.5f));
        Update();
        return card;
    }

    /// Signed-out Pro card with the Google button (or the in-progress state).
    internal static Card ProSignIn(VoiceTray voice, int width)
    {
        var card = new Card(width);
        int inner = width - 34;
        card.Controls.Add(Ui.Row(Ui.CardTitle(Get("ob.welcome.pro.title"), inner - 140), new ModeBadge(Get("ob.welcome.pro.badge"), false)));
        card.Controls.Add(Ui.Small(Get("ob.welcome.pro.body"), inner, size: 9.5f));
        if (voice.SigningIn)
        {
            card.Controls.Add(Ui.Small("…  " + Get("ob.welcome.signingIn"), inner, Theme.Text, 10f));
            card.Controls.Add(new BrandButton(Get("CancelSignIn"), ButtonKind.Link, async (_, _) => await voice.SignInAsync()));
        }
        else card.Controls.Add(new BrandButton(Get("ob.welcome.pro.google"), ButtonKind.Google, async (_, _) => await voice.SignInAsync()) { Enabled = !voice.AccountBusy });
        return card;
    }

    internal static Card Subscription(VoiceTray voice, int width)
    {
        var account = voice.Account!;
        var card = new Card(width, proof: !voice.IsPro);
        int inner = width - 38;
        string badge = account.Plan == "team" ? "billing.badge.team" : voice.IsPro ? "billing.badge.pro" : "billing.badge.free";
        card.Controls.Add(Ui.Row(Ui.Section(Get("billing.sectionTitle")), new Chip(Get(badge), voice.IsPro) { Margin = new Padding(10, 10, 0, 0) }));
        if (account.Agreement.Required)
        {
            card.Controls.Add(Ui.Small(Get("ConsentNeeded"), inner, Theme.Text, 10f));
            card.Controls.Add(new BrandButton(Get("ob.welcome.pro.google"), ButtonKind.Google, async (_, _) => await voice.SignInAsync()));
        }
        else if (voice.IsPro)
        {
            card.Controls.Add(Ui.CardTitle(Format("billing.pro.activeTitle", "19"), inner));
            card.Controls.Add(Ui.Small(Get("billing.pro.activeBody"), inner, size: 9.5f));
        }
        else
        {
            card.Controls.Add(Ui.CardTitle(Format("billing.upgrade.title", "19"), inner));
            card.Controls.Add(Ui.Small(Get("billing.upgrade.body"), inner, size: 9.5f));
            card.Controls.Add(new BrandButton(Format("billing.upgradeButton", "19"), ButtonKind.Primary, async (_, _) => await voice.BillingAsync(portal: false)) { Enabled = !voice.AccountBusy });
            card.Controls.Add(Ui.Small(Get("billing.freeLocalReadyNote"), inner, size: 9f));
        }
        var row = Ui.Row();
        if (voice.IsPro && account.Plan == "pro")
            row.Controls.Add(new BrandButton(Get("billing.manage"), ButtonKind.Ghost, async (_, _) => await voice.BillingAsync(portal: true)) { Enabled = !voice.AccountBusy });
        row.Controls.Add(new BrandButton(Get("billing.refresh"), ButtonKind.Ghost, async (_, _) => await voice.RefreshAsync()) { Enabled = !voice.AccountBusy });
        card.Controls.Add(row);
        return card;
    }
}
