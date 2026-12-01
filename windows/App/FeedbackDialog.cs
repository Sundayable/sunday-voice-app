using System.Net.Mail;
using static SundayVoice.Strings;

namespace SundayVoice;

/// In-app "Report a problem / Send feedback" dialog for Windows (works in Free Local and Pro without sign-in).
/// Diagnostic logs are attached ONLY when the user explicitly checks the consent box.
internal sealed class FeedbackDialog : Form
{
    private const int ContentWidth = 480;
    private readonly VoiceTray voice;
    private readonly Guid reportId = Guid.NewGuid();
    private string category = "bug";

    internal FeedbackDialog(VoiceTray voice)
    {
        this.voice = voice;
        Text = Get("feedback.title");
        Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
        AutoScaleMode = AutoScaleMode.Dpi;
        AutoScaleDimensions = new SizeF(96, 96);
        Font = Theme.Body(10f);
        BackColor = Theme.Ground;
        ForeColor = Theme.Text;
        ClientSize = new Size(560, 540);
        MinimumSize = new Size(520, 480);
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = false;
        MinimizeBox = false;
        StartPosition = FormStartPosition.CenterScreen;
        HandleCreated += (_, _) => Theme.ApplyWindowChrome(this);

        var column = Ui.Scroll(new Padding(32, 24, 24, 24));
        column.Controls.Add(Ui.Title(Get("feedback.title"), ContentWidth));
        column.Controls.Add(Ui.Small(Get("feedback.subtitle"), ContentWidth, size: 9.5f));

        var picker = new Segmented([Get("feedback.category.bug"), Get("feedback.category.feedback")], 0, 180);
        picker.Picked += index => category = index == 1 ? "feedback" : "bug";
        column.Controls.Add(picker);

        var message = new TextBox
        {
            Multiline = true,
            ScrollBars = ScrollBars.Vertical,
            Width = ContentWidth,
            Height = 140,
            MaxLength = 5000,
            Font = Theme.Body(10.5f),
            BackColor = Theme.Panel,
            ForeColor = Theme.Text,
            BorderStyle = BorderStyle.FixedSingle,
            Margin = new Padding(0, 10, 0, 8),
            AccessibleName = Get("feedback.title"),
        };
        column.Controls.Add(message);

        column.Controls.Add(Ui.Small(Get("feedback.emailLabel"), ContentWidth, size: 9f));
        var email = Ui.Input(Get("feedback.emailPlaceholder"), ContentWidth);
        email.MaxLength = 254;
        if (voice.Account?.Identity.Email is { } knownEmail) email.Text = knownEmail;
        column.Controls.Add(email);

        var attachLogs = Ui.Check(Get("feedback.attachLogs"), false, ContentWidth);
        column.Controls.Add(attachLogs);

        var status = Ui.Status(ContentWidth);
        column.Controls.Add(status);

        bool sending = false;
        bool sent = false;
        BrandButton? send = null;

        void RefreshState()
        {
            bool hasMsg = message.Text.Trim().Length >= 3;
            send!.Enabled = !sending && !sent && hasMsg;
            send.Text = Get(sending ? "feedback.sending" : "feedback.send");
            message.Enabled = email.Enabled = attachLogs.Enabled = !sending && !sent;
        }

        send = new BrandButton(Get("feedback.send"), ButtonKind.Primary, async (_, _) =>
        {
            if (!send!.Enabled) return;
            string cleanEmail = email.Text.Trim();
            if (!string.IsNullOrEmpty(cleanEmail))
            {
                bool validEmail = MailAddress.TryCreate(cleanEmail, out var addr) && addr.Address == cleanEmail && addr.Host.Contains('.');
                if (!validEmail)
                {
                    Ui.SetStatus(status, Get("feedback.invalidEmail"), false);
                    return;
                }
            }
            sending = true;
            Ui.SetStatus(status, "", true);
            RefreshState();
            bool ok = await voice.SubmitFeedbackAsync(
                reportId,
                category,
                message.Text.Trim(),
                string.IsNullOrEmpty(cleanEmail) ? null : cleanEmail,
                attachLogs.Checked);
            sending = false;
            sent = ok;
            Ui.SetStatus(status, Get(ok ? "feedback.sent" : "feedback.failed"), ok);
            RefreshState();
        });

        message.TextChanged += (_, _) => RefreshState();
        column.Controls.Add(send);
        RefreshState();
        Controls.Add(column);
    }
}
