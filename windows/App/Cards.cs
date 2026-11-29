using System.Net.Mail;
using static SundayVoice.Strings;

namespace SundayVoice;

/// Cards shared by Settings and onboarding, matching the Mac components of the same name.
internal static class Cards
{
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
