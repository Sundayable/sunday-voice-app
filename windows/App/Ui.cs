using System.Drawing.Drawing2D;

namespace SundayVoice;

internal enum ButtonKind { Primary, Ghost, Compact, Link, Google }

/// Owner-drawn button with the Mac app's PrimaryButton / GhostButton geometry.
internal sealed class BrandButton : Control
{
    private readonly ButtonKind kind;
    private bool hover, pressed;

    internal BrandButton(string text, ButtonKind kind, EventHandler? click = null)
    {
        this.kind = kind;
        Text = text;
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint
            | ControlStyles.ResizeRedraw | ControlStyles.SupportsTransparentBackColor | ControlStyles.Selectable, true);
        BackColor = Color.Transparent;
        Cursor = Cursors.Hand;
        Font = kind switch
        {
            ButtonKind.Primary => Theme.Display(10.5f, true),
            ButtonKind.Link => Theme.Body(9.5f, true),
            ButtonKind.Google => Theme.Body(10f, true),
            ButtonKind.Compact => Theme.Display(9.5f, true),
            _ => Theme.Display(10f, true)
        };
        Margin = new Padding(0, 4, 10, 4);
        if (click is not null) Click += click;
        AccessibleRole = AccessibleRole.PushButton;
        AccessibleName = text;
        Fit();
    }

    protected override void OnTextChanged(EventArgs e) { base.OnTextChanged(e); AccessibleName = Text; Fit(); Invalidate(); }

    private void Fit()
    {
        var text = TextRenderer.MeasureText(Text, Font, Size.Empty, TextFormatFlags.SingleLine | TextFormatFlags.NoPadding);
        Size = kind switch
        {
            ButtonKind.Primary => new Size(text.Width + 48, Math.Max(40, text.Height + 18)),
            ButtonKind.Compact => new Size(text.Width + 32, 34),
            ButtonKind.Link => new Size(text.Width + 4, text.Height + 6),
            ButtonKind.Google => new Size(text.Width + 62, 38),
            _ => new Size(text.Width + 40, 36)
        };
    }

    protected override void OnMouseEnter(EventArgs e) { hover = true; Invalidate(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hover = pressed = false; Invalidate(); base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { pressed = true; Focus(); Invalidate(); base.OnMouseDown(e); }
    protected override void OnMouseUp(MouseEventArgs e) { pressed = false; Invalidate(); base.OnMouseUp(e); }
    protected override void OnEnabledChanged(EventArgs e) { Cursor = Enabled ? Cursors.Hand : Cursors.Default; Invalidate(); base.OnEnabledChanged(e); }
    protected override void OnGotFocus(EventArgs e) { Invalidate(); base.OnGotFocus(e); }
    protected override void OnLostFocus(EventArgs e) { Invalidate(); base.OnLostFocus(e); }

    protected override bool IsInputKey(Keys keyData) => keyData is Keys.Enter or Keys.Space || base.IsInputKey(keyData);

    protected override void OnKeyUp(KeyEventArgs e)
    {
        if (e.KeyCode is Keys.Enter or Keys.Space && Enabled) OnClick(EventArgs.Empty);
        base.OnKeyUp(e);
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        var g = e.Graphics;
        Theme.Smooth(g);
        double opacity = Enabled ? 1 : 0.35;
        Color structure = Theme.Alpha(Theme.Structure, opacity);
        var flags = TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine;
        switch (kind)
        {
            case ButtonKind.Primary:
            case ButtonKind.Compact:
            {
                int shadow = kind == ButtonKind.Primary ? 3 : 2;
                int offset = pressed ? 2 : 0;
                float radius = kind == ButtonKind.Primary ? 12 : 10;
                var face = new RectangleF(1 + offset, 1 + offset, Width - shadow - 3, Height - shadow - 3);
                using (var path = Theme.Round(new RectangleF(face.X + (pressed ? 1 : shadow), face.Y + (pressed ? 1 : shadow), face.Width, face.Height), radius))
                using (var brush = new SolidBrush(Theme.Alpha(Theme.Structure, 0.2 * opacity))) g.FillPath(brush, path);
                using (var path = Theme.Round(face, radius))
                {
                    using var fill = new SolidBrush(hover && Enabled ? Theme.Blend(Theme.Structure, Theme.Ground, 0.88) : structure);
                    g.FillPath(fill, path);
                    using var pen = new Pen(structure, kind == ButtonKind.Primary ? 2 : 1.5f);
                    g.DrawPath(pen, path);
                }
                TextRenderer.DrawText(g, Text, Font, Rectangle.Round(face), Theme.Alpha(Theme.OnStructure, opacity), flags);
                break;
            }
            case ButtonKind.Ghost:
            {
                var face = new RectangleF(1, 1, Width - 3, Height - 3);
                using var path = Theme.Round(face, 11);
                if (hover && Enabled) { using var fill = new SolidBrush(Theme.Alpha(Theme.Structure, 0.06)); g.FillPath(fill, path); }
                using var pen = new Pen(structure, 2);
                g.DrawPath(pen, path);
                TextRenderer.DrawText(g, Text, Font, Rectangle.Round(face), structure, flags);
                break;
            }
            case ButtonKind.Google:
            {
                var face = new RectangleF(0.5f, 0.5f, Width - 2, Height - 2);
                using var path = Theme.Round(face, 10);
                using (var fill = new SolidBrush(hover ? Color.FromArgb(246, 246, 246) : Color.White)) g.FillPath(fill, path);
                using (var pen = new Pen(Color.FromArgb(36, 0, 0, 0))) g.DrawPath(pen, path);
                DrawGoogle(g, new RectangleF(14, (Height - 17) / 2f, 17, 17));
                TextRenderer.DrawText(g, Text, Font, new Rectangle(38, 0, Width - 46, Height), Color.FromArgb(31, 31, 31),
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine);
                break;
            }
            default:
                TextRenderer.DrawText(g, Text, Font, ClientRectangle, structure, flags);
                using (var pen = new Pen(Theme.Alpha(Theme.Structure, hover ? 0.9 : 0.35 * opacity)))
                    g.DrawLine(pen, 2, Height - 3, Width - 2, Height - 3);
                break;
        }
        if (Focused && ShowFocusCues)
        {
            using var focus = new Pen(Theme.Approval, 1.5f) { DashStyle = DashStyle.Dot };
            g.DrawRectangle(focus, 0, 0, Width - 1, Height - 1);
        }
    }

    private static void DrawGoogle(Graphics g, RectangleF r)
    {
        float w = r.Width * 0.2f;
        var arc = new RectangleF(r.X + w / 2, r.Y + w / 2, r.Width - w, r.Height - w);
        void Arc(int color, float start, float sweep) { using var pen = new Pen(Theme.Hex((uint)color), w); g.DrawArc(pen, arc, start, sweep); }
        Arc(0xEA4335, 200, 110);
        Arc(0xFBBC05, 145, 60);
        Arc(0x34A853, 45, 100);
        Arc(0x4285F4, -15, 60);
        using var bar = new SolidBrush(Theme.Hex(0x4285F4));
        g.FillRectangle(bar, r.X + r.Width / 2, r.Y + r.Height / 2 - w / 2, r.Width / 2 - w / 4, w);
    }
}

/// Rounded card panel; "proof" cards have a heavy border with a solid offset block behind, like the Mac.
internal class Card : FlowLayoutPanel
{
    private bool proof;
    internal bool Proof { get => proof; set { proof = value; Padding = Pad(); Invalidate(); } }

    internal Card(int width, bool proof = false)
    {
        this.proof = proof;
        MinimumSize = new Size(width, 0);
        MaximumSize = new Size(width, 0);
        FlowDirection = FlowDirection.TopDown;
        WrapContents = false;
        AutoSize = true;
        AutoSizeMode = AutoSizeMode.GrowAndShrink;
        Padding = Pad();
        Margin = new Padding(0, 0, 0, 12);
        DoubleBuffered = true;
        ResizeRedraw = true;
        BackColor = Color.Transparent;
    }

    private Padding Pad() => proof ? new Padding(16, 16, 20, 20) : new Padding(16);

    protected override void OnPaintBackground(PaintEventArgs e)
    {
        using (var ground = new SolidBrush(Parent?.BackColor is { A: 255 } back ? back : Theme.Ground)) e.Graphics.FillRectangle(ground, ClientRectangle);
        var g = e.Graphics;
        Theme.Smooth(g);
        float inset = proof ? 4 : 0;
        var face = new RectangleF(1, 1, Width - 3 - inset, Height - 3 - inset);
        if (proof)
        {
            using var block = Theme.Round(new RectangleF(face.X + 4, face.Y + 4, face.Width, face.Height), 12);
            using var solid = new SolidBrush(Theme.Structure);
            g.FillPath(solid, block);
        }
        using var path = Theme.Round(face, 12);
        using (var fill = new SolidBrush(Theme.Panel)) g.FillPath(fill, path);
        using var pen = new Pen(proof ? Theme.Structure : Theme.Rule, proof ? 2 : 1);
        g.DrawPath(pen, path);
    }
}

/// Mono capsule chip ("Default · Free", "On").
internal sealed class Chip : Control
{
    private readonly bool on;
    internal Chip(string text, bool on)
    {
        this.on = on;
        Text = text.ToUpperInvariant();
        Font = Theme.Label(7.8f);
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.SupportsTransparentBackColor, true);
        BackColor = Color.Transparent;
        var size = TextRenderer.MeasureText(Text, Font);
        Size = new Size(size.Width + (on ? 30 : 18), 22);
        Margin = new Padding(8, 2, 0, 2);
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        var g = e.Graphics;
        Theme.Smooth(g);
        using var path = Theme.Round(new RectangleF(0, 0, Width - 1, Height - 1), 11);
        using (var fill = new SolidBrush(on ? Theme.Approval : Theme.Well)) g.FillPath(fill, path);
        Color text = on ? Theme.PaperColor : Theme.Muted;
        if (on)
        {
            using var pen = new Pen(text, 1.6f) { StartCap = LineCap.Round, EndCap = LineCap.Round };
            g.DrawLines(pen, [new PointF(9, 11), new PointF(12, 14), new PointF(17, 8)]);
        }
        TextRenderer.DrawText(g, Text, Font, new Rectangle(on ? 20 : 0, 0, Width - (on ? 20 : 0), Height), text,
            TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine);
    }
}

/// "Free Local & Pro" / "Pro only" badge.
internal sealed class ModeBadge : Control
{
    private readonly bool pro;
    internal ModeBadge(string text, bool pro)
    {
        this.pro = pro;
        Text = text.ToUpperInvariant();
        Font = Theme.Label(7.2f);
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.SupportsTransparentBackColor, true);
        BackColor = Color.Transparent;
        var size = TextRenderer.MeasureText(Text, Font);
        Size = new Size(size.Width + (pro ? 26 : 14), 20);
        Margin = new Padding(8, 3, 0, 0);
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        var g = e.Graphics;
        Theme.Smooth(g);
        Color tone = pro ? Theme.Structure : Theme.Approval;
        using var path = Theme.Round(new RectangleF(0.5f, 0.5f, Width - 2, Height - 2), 8);
        using (var fill = new SolidBrush(Theme.Well)) g.FillPath(fill, path);
        using (var pen = new Pen(Theme.Alpha(tone, 0.45))) g.DrawPath(pen, path);
        int left = 0;
        if (pro) { DrawLock(g, new RectangleF(7, 5, 8, 10), tone); left = 12; }
        TextRenderer.DrawText(g, Text, Font, new Rectangle(left, 0, Width - left, Height), pro ? Theme.Text : Theme.Approval,
            TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine);
    }

    internal static void DrawLock(Graphics g, RectangleF r, Color color)
    {
        using var pen = new Pen(color, 1.3f);
        g.DrawArc(pen, r.X + r.Width * 0.18f, r.Y, r.Width * 0.64f, r.Height * 0.7f, 180, 180);
        using var brush = new SolidBrush(color);
        g.FillRectangle(brush, r.X, r.Y + r.Height * 0.42f, r.Width, r.Height * 0.58f);
    }
}

/// Windows-style on/off switch drawn in brand colours.
internal sealed class Toggle : Control
{
    private bool on;
    internal event EventHandler? Changed;
    internal bool Checked { get => on; set { if (on == value) return; on = value; Invalidate(); } }

    internal Toggle(bool value, string accessibleName)
    {
        on = value;
        Size = new Size(44, 24);
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint
            | ControlStyles.SupportsTransparentBackColor | ControlStyles.Selectable, true);
        BackColor = Color.Transparent;
        Cursor = Cursors.Hand;
        AccessibleRole = AccessibleRole.CheckButton;
        AccessibleName = accessibleName;
        Margin = new Padding(12, 2, 0, 2);
    }

    protected override void OnClick(EventArgs e) { Focus(); Flip(); base.OnClick(e); }
    protected override bool IsInputKey(Keys keyData) => keyData == Keys.Space || base.IsInputKey(keyData);
    protected override void OnKeyUp(KeyEventArgs e) { if (e.KeyCode == Keys.Space) Flip(); base.OnKeyUp(e); }

    private void Flip()
    {
        if (!Enabled) return;
        on = !on;
        Invalidate();
        Changed?.Invoke(this, EventArgs.Empty);
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        var g = e.Graphics;
        Theme.Smooth(g);
        double opacity = Enabled ? 1 : 0.4;
        var track = new RectangleF(1, 2, Width - 3, Height - 5);
        using var path = Theme.Round(track, track.Height / 2);
        using (var fill = new SolidBrush(Theme.Alpha(on ? Theme.Approval : Theme.Panel, opacity))) g.FillPath(fill, path);
        using (var pen = new Pen(Theme.Alpha(on ? Theme.Approval : Theme.Muted, opacity), 1.2f)) g.DrawPath(pen, path);
        float knob = track.Height - 8;
        float x = on ? track.Right - knob - 4 : track.X + 4;
        using var brush = new SolidBrush(Theme.Alpha(on ? Theme.PaperColor : Theme.Muted, opacity));
        g.FillEllipse(brush, x, track.Y + 4, knob, knob);
        if (Focused && ShowFocusCues)
        {
            using var focus = new Pen(Theme.Approval, 1.2f) { DashStyle = DashStyle.Dot };
            g.DrawRectangle(focus, 0, 0, Width - 1, Height - 1);
        }
    }
}

/// Two or three-way segmented control (mode picker, language switch).
internal sealed class Segmented : Control
{
    private readonly string[] items;
    private readonly bool[] locked;
    private int selected;
    internal event Action<int>? Picked;
    internal int Selected { get => selected; set { selected = value; Invalidate(); } }

    internal Segmented(string[] items, int selected, int segmentWidth, bool[]? locked = null)
    {
        this.items = items;
        this.selected = selected;
        this.locked = locked ?? new bool[items.Length];
        Font = Theme.Body(9.5f, true);
        Size = new Size(segmentWidth * items.Length + 8, 40);
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint
            | ControlStyles.SupportsTransparentBackColor | ControlStyles.Selectable, true);
        BackColor = Color.Transparent;
        Cursor = Cursors.Hand;
        AccessibleRole = AccessibleRole.PageTabList;
        Margin = new Padding(0, 6, 0, 6);
    }

    private float SegmentWidth => (Width - 8f) / items.Length;

    protected override void OnMouseClick(MouseEventArgs e)
    {
        int index = Math.Clamp((int)((e.X - 4) / SegmentWidth), 0, items.Length - 1);
        Picked?.Invoke(index);
        base.OnMouseClick(e);
    }

    protected override bool IsInputKey(Keys keyData) => keyData is Keys.Left or Keys.Right || base.IsInputKey(keyData);
    protected override void OnKeyDown(KeyEventArgs e)
    {
        if (e.KeyCode == Keys.Left && selected > 0) Picked?.Invoke(selected - 1);
        if (e.KeyCode == Keys.Right && selected < items.Length - 1) Picked?.Invoke(selected + 1);
        base.OnKeyDown(e);
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        var g = e.Graphics;
        Theme.Smooth(g);
        using (var frame = Theme.Round(new RectangleF(0.5f, 0.5f, Width - 2, Height - 2), 10))
        {
            using var fill = new SolidBrush(Theme.Well);
            g.FillPath(fill, frame);
            using var pen = new Pen(Theme.Rule);
            g.DrawPath(pen, frame);
        }
        for (int i = 0; i < items.Length; i++)
        {
            var r = new RectangleF(4 + i * SegmentWidth, 4, SegmentWidth, Height - 9);
            bool on = i == selected;
            if (on)
            {
                using var seg = Theme.Round(r, 8);
                using var fill = new SolidBrush(Theme.Structure);
                g.FillPath(fill, seg);
            }
            Color text = on ? Theme.OnStructure : Theme.Text;
            int lockWidth = locked[i] ? 14 : 0;
            var size = TextRenderer.MeasureText(items[i], Font);
            float start = r.X + (r.Width - size.Width - lockWidth) / 2;
            if (locked[i]) ModeBadge.DrawLock(g, new RectangleF(start, r.Y + r.Height / 2 - 6, 9, 11), text);
            TextRenderer.DrawText(g, items[i], Font, new Rectangle((int)(start + lockWidth), (int)r.Y, size.Width + 4, (int)r.Height), text,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine);
        }
        if (Focused && ShowFocusCues)
        {
            using var focus = new Pen(Theme.Approval, 1.2f) { DashStyle = DashStyle.Dot };
            g.DrawRectangle(focus, 0, 0, Width - 1, Height - 1);
        }
    }
}

/// Microphone level bars (28 capsules, like the Mac mic check).
internal sealed class LevelBars : Control
{
    private float level;
    internal float Level { get => level; set { level = Math.Clamp(value, 0, 1); Invalidate(); } }

    internal LevelBars()
    {
        Size = new Size(28 * 9, 56);
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.SupportsTransparentBackColor, true);
        BackColor = Color.Transparent;
        Margin = new Padding(0, 8, 0, 8);
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        var g = e.Graphics;
        Theme.Smooth(g);
        using var brush = new SolidBrush(Theme.Alpha(Theme.Structure, level > 0.15 ? 1 : 0.3));
        for (int i = 0; i < 28; i++)
        {
            float height = Math.Max(4, Height * level * (0.35f + 0.65f * MathF.Abs(MathF.Sin(i * 0.7f))));
            using var bar = Theme.Round(new RectangleF(i * 9, (Height - height) / 2, 5, height), 2.5f);
            g.FillPath(brush, bar);
        }
    }
}

/// Keycap chips for a shortcut: "Hold [Ctrl] + [Win]".
internal sealed class KeyCaps : Control
{
    private string verb = "";
    private string[] caps = [];
    private bool lit;
    private double opacity = 1;

    internal KeyCaps()
    {
        Font = Theme.Body(9.5f, true);
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.UserPaint | ControlStyles.SupportsTransparentBackColor, true);
        BackColor = Color.Transparent;
        Height = 32;
        Margin = new Padding(0, 2, 8, 2);
    }

    internal void Set(string verb, string[] caps, bool lit = false, double opacity = 1)
    {
        this.verb = verb;
        this.caps = caps;
        this.lit = lit;
        this.opacity = opacity;
        int width = verb.Length > 0 ? TextRenderer.MeasureText(verb, Theme.Body(9.5f)).Width + 6 : 0;
        foreach (string cap in caps) width += Math.Max(44, TextRenderer.MeasureText(cap, Font).Width + 18) + 20;
        Width = Math.Max(1, width);
        AccessibleName = (verb + " " + string.Join(" + ", caps)).Trim();
        Invalidate();
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        var g = e.Graphics;
        Theme.Smooth(g);
        float x = 0;
        Color text = Theme.Alpha(Theme.Text, opacity);
        if (verb.Length > 0)
        {
            var size = TextRenderer.MeasureText(verb, Theme.Body(9.5f));
            TextRenderer.DrawText(g, verb, Theme.Body(9.5f), new Rectangle(0, 0, size.Width + 2, Height), Theme.Alpha(Theme.Muted, opacity),
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine);
            x = size.Width + 6;
        }
        for (int i = 0; i < caps.Length; i++)
        {
            float width = Math.Max(44, TextRenderer.MeasureText(caps[i], Font).Width + 18);
            var r = new RectangleF(x, 2, width, Height - 6);
            using (var edge = Theme.Round(new RectangleF(r.X, r.Y + 2, r.Width, r.Height), 7))
            using (var edgeBrush = new SolidBrush(Theme.Alpha(Theme.Structure, 0.22 * opacity))) g.FillPath(edgeBrush, edge);
            using (var face = Theme.Round(r, 7))
            {
                using var fill = new SolidBrush(Theme.Alpha(lit ? Theme.Structure : Theme.Panel, Math.Max(opacity, 0.5)));
                g.FillPath(fill, face);
                using var pen = new Pen(Theme.Alpha(Theme.Structure, 0.55 * opacity));
                g.DrawPath(pen, face);
            }
            TextRenderer.DrawText(g, caps[i], Font, Rectangle.Round(r), lit ? Theme.OnStructure : text,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine);
            x += width;
            if (i < caps.Length - 1)
            {
                TextRenderer.DrawText(g, "+", Font, new Rectangle((int)x, 0, 20, Height), Theme.Alpha(Theme.Muted, opacity),
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter);
                x += 20;
            }
        }
    }
}

/// Checkbox whose label wraps (WinForms CheckBox clips long auto-sized text).
internal sealed class WrapCheck : FlowLayoutPanel
{
    private readonly CheckBox box;
    internal event EventHandler? CheckedChanged;
    internal bool Checked { get => box.Checked; set => box.Checked = value; }

    internal WrapCheck(string text, bool value, int width)
    {
        AutoSize = true;
        AutoSizeMode = AutoSizeMode.GrowAndShrink;
        WrapContents = false;
        Margin = new Padding(0, 4, 0, 4);
        BackColor = Color.Transparent;
        box = new CheckBox { Checked = value, AutoSize = false, Size = new Size(18, 20), Margin = new Padding(0, 1, 6, 0), AccessibleName = text, FlatStyle = FlatStyle.System };
        var label = new Label
        {
            Text = text, AutoSize = true, MaximumSize = new Size(width - 26, 0), Font = Theme.Body(10f), ForeColor = Theme.Text,
            Margin = new Padding(0, 1, 0, 0), UseMnemonic = false, Cursor = Cursors.Hand
        };
        label.Click += (_, _) => { if (Enabled) box.Checked = !box.Checked; };
        box.CheckedChanged += (_, _) => CheckedChanged?.Invoke(this, EventArgs.Empty);
        Controls.AddRange([box, label]);
    }
}

internal static class Ui
{
    internal static Label Title(string text, int width) => new()
    {
        Text = text, Font = Theme.Display(Strings.Korean ? 20f : 22f), ForeColor = Theme.Text, AutoSize = true,
        MaximumSize = new Size(width, 0), Margin = new Padding(0, 0, 0, 6), UseMnemonic = false
    };

    internal static Label Body(string text, int width, float size = 11f, bool muted = true) => new()
    {
        Text = text, Font = Theme.Body(size), ForeColor = muted ? Theme.Muted : Theme.Text, AutoSize = true,
        MaximumSize = new Size(width, 0), Margin = new Padding(0, 0, 0, 14), UseMnemonic = false
    };

    internal static Label CardTitle(string text, int width) => new()
    {
        Text = text, Font = Theme.Display(12f), ForeColor = Theme.Text, AutoSize = true,
        MaximumSize = new Size(width, 0), Margin = new Padding(0, 2, 0, 4), UseMnemonic = false
    };

    internal static Label Small(string text, int width, Color? color = null, float size = 9.5f) => new()
    {
        Text = text, Font = Theme.Body(size), ForeColor = color ?? Theme.Muted, AutoSize = true,
        MaximumSize = new Size(width, 0), Margin = new Padding(0, 2, 0, 6), UseMnemonic = false
    };

    internal static Label Section(string text) => new()
    {
        Text = Strings.Korean ? text : text.ToUpperInvariant(), Font = Theme.Label(8f), ForeColor = Theme.Muted, AutoSize = true,
        Margin = new Padding(0, 14, 0, 6), UseMnemonic = false
    };

    internal static FlowLayoutPanel Row(params Control[] controls)
    {
        var row = new FlowLayoutPanel
        {
            AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, WrapContents = false, Margin = new Padding(0),
            BackColor = Color.Transparent
        };
        row.Controls.AddRange(controls);
        return row;
    }

    internal static FlowLayoutPanel Stack(params Control[] controls)
    {
        var stack = new FlowLayoutPanel
        {
            AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink, WrapContents = false, FlowDirection = FlowDirection.TopDown,
            Margin = new Padding(0), BackColor = Color.Transparent
        };
        stack.Controls.AddRange(controls);
        return stack;
    }

    /// A toggle row: title (+ optional detail) on the left, switch on the right.
    internal static Control ToggleRow(string title, string? detail, bool value, int width, Action<bool> changed)
    {
        var toggle = new Toggle(value, title);
        toggle.Changed += (_, _) => changed(toggle.Checked);
        var text = Stack(new Label
        {
            Text = title, Font = Theme.Body(10.5f, true), ForeColor = Theme.Text, AutoSize = true,
            MaximumSize = new Size(width - 70, 0), Margin = new Padding(0, 2, 0, 2), UseMnemonic = false
        });
        if (detail is not null) text.Controls.Add(Small(detail, width - 70, size: 9f));
        var table = new TableLayoutPanel { ColumnCount = 2, RowCount = 1, AutoSize = true, Width = width, Margin = new Padding(0, 4, 0, 4), BackColor = Color.Transparent };
        table.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, width - 60));
        table.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 60));
        table.Controls.Add(text, 0, 0);
        table.Controls.Add(toggle, 1, 0);
        return table;
    }

    internal static Panel Divider(int width) => new() { Height = 1, Width = width, BackColor = Theme.Rule, Margin = new Padding(0, 8, 0, 8) };

    internal static WrapCheck Check(string text, bool value, int width) => new(text, value, width);

    internal static TextBox Input(string placeholder, int width) => new()
    {
        PlaceholderText = placeholder, AccessibleName = placeholder, Width = width, Font = Theme.Body(10.5f),
        BorderStyle = BorderStyle.FixedSingle, BackColor = Theme.Panel, ForeColor = Theme.Text, Margin = new Padding(0, 4, 8, 4)
    };

    internal static ComboBox Picker(string[] items, int selected, int width)
    {
        var box = new ComboBox
        {
            DropDownStyle = ComboBoxStyle.DropDownList, Width = width, Font = Theme.Body(10f), FlatStyle = FlatStyle.Flat,
            BackColor = Theme.Panel, ForeColor = Theme.Text, Margin = new Padding(0, 4, 0, 4)
        };
        box.Items.AddRange(items);
        box.SelectedIndex = Math.Clamp(selected, 0, items.Length - 1);
        return box;
    }

    /// Scrollable content column with a fixed width; the parent provides the ground colour.
    internal static FlowLayoutPanel Scroll(Padding padding) => new()
    {
        Dock = DockStyle.Fill, AutoScroll = true, FlowDirection = FlowDirection.TopDown, WrapContents = false,
        Padding = padding, BackColor = Theme.Ground
    };

    /// Status line with a check (ok) or exclamation (warning) glyph.
    internal static Label Status(int width) => new()
    {
        AutoSize = true, MaximumSize = new Size(width, 0), Font = Theme.Body(9.5f, true), ForeColor = Theme.Text,
        Margin = new Padding(0, 6, 0, 4), UseMnemonic = false, Visible = false
    };

    internal static void SetStatus(Label label, string? text, bool ok)
    {
        label.Visible = !string.IsNullOrEmpty(text);
        if (text is null) return;
        label.Text = (ok ? "✓  " : "!  ") + text;
        label.ForeColor = ok ? Theme.Approval : Theme.Text;
    }
}
