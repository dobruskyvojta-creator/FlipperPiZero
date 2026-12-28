#!/bin/bash
# Zelený panel v C. Spusťte jako běžný uživatel:  bash setup.sh
# Vlastní GIF dejte vedle skriptu do složky GIF pod jménem postava.gif
set -e
if [ "$(id -u)" = 0 ]; then echo "Spusťte bez sudo: bash setup.sh"; exit 1; fi
SRC="$(cd "$(dirname "$0")" && pwd)"

sudo apt update
sudo apt install -y --no-install-recommends labwc gcc libc6-dev pkg-config libgtk-3-dev \
  libvte-2.91-dev gifsicle fonts-dejavu libgl1-mesa-dri libegl-mesa0

mkdir -p ~/panel ~/.config/labwc
for f in ~/.config/labwc/rc.xml ~/.config/labwc/autostart ~/.profile; do
  if [ -f "$f" ] && [ ! -f "$f.zaloha" ]; then cp "$f" "$f.zaloha"; fi
done

cat > ~/panel/panel.c <<'PANEL_C'
/* Zeleny retro panel pro Raspberry Pi Zero 2 (C, GTK3, VTE).
 * Vzdy existuje jen otevrena stranka, pri prepnuti se predchozi zrusi. */
#include <signal.h>
#include <string.h>
#include <time.h>
#include <vte/vte.h>

/* ---------- DATA: zatim pevne hodnoty ---------- */
static const char *STATS[][2] = {
    {"JMÉNO", "Raspberry Pi Zero 2 WH"},
    {"CPU TEMP", "45 °C"},
    {"PAMĚŤ", "100 / 200 MB volných"},
    {"IP", "192.168.1.100"},
};
static const char *MODES[][2] = {
    {"MOD 1", "Popis prvního modu. Sem doplníme, co dělá."},
    {"MOD 2", "Popis druhého modu. Sem doplníme, co dělá."},
    {"MOD 3", "Popis třetího modu. Sem doplníme, co dělá."},
};
#define N_MODES ((int)G_N_ELEMENTS(MODES))

static const char *CSS =
    "* { font-family: 'DejaVu Sans Mono'; font-size: 17px; color: #33ff66;"
    "    text-shadow: none; -gtk-icon-shadow: none; }"
    "window, viewport, .page { background: #000; }"
    "button { background: #000; background-image: none; box-shadow: none;"
    "    border: 2px solid transparent; border-radius: 0; padding: 8px 10px; min-height: 30px; }"
    "button:active, button:active label { background: #33ff66; color: #000; }"
    ".topbar { border-bottom: 2px solid #33ff66; padding: 3px; }"
    ".tab.selected { border-color: #33ff66; background: #0a3d18; }"
    ".boxed { border: 2px solid #33ff66; padding: 12px; }"
    ".outlined { border-color: #1c8c3a; }"
    ".item.selected { border: 3px solid #33ff66; background: #0a3d18; }"
    ".key { border: 1px solid #1c8c3a; padding: 0; min-width: 0; min-height: 40px; }"
    ".key.on { background: #0a3d18; border-color: #33ff66; }"
    ".title { font-size: 22px; font-weight: bold; }"
    ".dim { color: #1fa844; }"
    ".shade { background: rgba(0,0,0,0.88); }"
    ".popup { background: #000; border: 4px double #33ff66; padding: 24px 32px; }";

enum { STAT, MODS, CONSOLE, N_PAGES };

static GtkWidget *content, *overlay, *popup, *kbd, *term, *clock_label;
static GtkWidget *tabs[N_PAGES], *mode_buttons[N_MODES];
static GtkWidget *mode_title, *mode_desc, *mode_action;
static int page = -1, selected = -1;
static gboolean active[N_MODES];

/* ---------- pomocne funkce ---------- */
static GtkWidget *cls(GtkWidget *w, const char *name) {
    gtk_style_context_add_class(gtk_widget_get_style_context(w), name);
    return w;
}
static void set_cls(GtkWidget *w, const char *name, gboolean on) {
    GtkStyleContext *c = gtk_widget_get_style_context(w);
    if (on) gtk_style_context_add_class(c, name);
    else gtk_style_context_remove_class(c, name);
}
static GtkWidget *button(const char *text, GCallback cb, gpointer data, const char *class_name) {
    GtkWidget *b = cls(gtk_button_new_with_label(text), class_name);
    gtk_widget_set_can_focus(b, FALSE);
    if (cb) g_signal_connect(b, "clicked", cb, data);
    return b;
}
static GtkWidget *label(const char *text, const char *class_name) {
    GtkWidget *l = gtk_label_new(text);
    gtk_label_set_xalign(GTK_LABEL(l), 0);
    if (class_name) cls(l, class_name);
    return l;
}
static void pack(GtkWidget *box, GtkWidget *w, gboolean expand) {
    gtk_box_pack_start(GTK_BOX(box), w, expand, expand, 0);
}

/* ---------- klavesnice (jen pro konzoli) ---------- */
enum { K_TEXT, K_SHIFT, K_CTRL, K_CZ, K_SYM };
static int layer_sym, mod_shift, mod_ctrl, mod_cz;
static void build_keyboard(void);

/* Ceske znaky: stejne klavesy jako zaklad, E s hackem je na W, U s krouzkem na J */
static const char *cz_variant(const char *k) {
    static const char *map[][2] = {
        {"e","é"},{"w","ě"},{"r","ř"},{"t","ť"},{"y","ý"},{"u","ú"},{"i","í"},{"o","ó"},
        {"a","á"},{"s","š"},{"d","ď"},{"j","ů"},{"z","ž"},{"c","č"},{"n","ň"}};
    for (guint i = 0; i < G_N_ELEMENTS(map); i++)
        if (!strcmp(k, map[i][0])) return map[i][1];
    return k;
}

static gboolean rebuild_later(gpointer d) {
    (void)d;
    if (kbd) build_keyboard();   /* jen pri otevrene konzoli */
    return G_SOURCE_REMOVE;
}

static void on_key(GtkButton *b, gpointer data) {
    int kind = GPOINTER_TO_INT(data);
    if (kind != K_TEXT) {
        if (kind == K_SHIFT) mod_shift = !mod_shift;
        if (kind == K_CTRL) mod_ctrl = !mod_ctrl;
        if (kind == K_CZ) { mod_cz = !mod_cz; layer_sym = 0; }
        if (kind == K_SYM) { layer_sym = !layer_sym; mod_cz = 0; }
        g_idle_add(rebuild_later, NULL);
        return;
    }
    const char *send = g_object_get_data(G_OBJECT(b), "send");
    char ctrl[2] = {0, 0};
    if (mod_ctrl && strlen(send) == 1 && g_ascii_isalpha(send[0])) {
        ctrl[0] = g_ascii_toupper(send[0]) & 0x1f;
        send = ctrl;
    }
    vte_terminal_feed_child(VTE_TERMINAL(term), send, strlen(send));
    if (mod_shift || mod_ctrl) {   /* Shift a Ctrl plati na jeden znak */
        mod_shift = mod_ctrl = 0;
        g_idle_add(rebuild_later, NULL);
    }
}

/* width = sirka v dilcich mrizky (bezna klavesa 2) */
static void add_key(GtkWidget *grid, int *col, int row, int width,
                    const char *text, const char *send, int kind, gboolean on) {
    GtkWidget *b = button(text, G_CALLBACK(on_key), GINT_TO_POINTER(kind), "key");
    if (send) g_object_set_data_full(G_OBJECT(b), "send", g_strdup(send), g_free);
    if (on) cls(b, "on");
    gtk_widget_set_hexpand(b, TRUE);
    gtk_grid_attach(GTK_GRID(grid), b, *col, row, width, 1);
    *col += width;
}

static void add_chars(GtkWidget *grid, int *col, int row, const char *chars) {
    for (const char *p = chars; *p; p = g_utf8_next_char(p)) {
        char *k = g_utf8_substring(p, 0, 1);
        const char *v = mod_cz ? cz_variant(k) : k;
        char *t = mod_shift ? g_utf8_strup(v, -1) : g_strdup(v);
        add_key(grid, col, row, 2, t, t, K_TEXT, FALSE);
        g_free(t);
        g_free(k);
    }
}

static void build_keyboard(void) {
    GList *old = gtk_container_get_children(GTK_CONTAINER(kbd));
    g_list_free_full(old, (GDestroyNotify)gtk_widget_destroy);
    GtkWidget *g = gtk_grid_new();
    gtk_grid_set_column_homogeneous(GTK_GRID(g), TRUE);
    int c = 0;
    add_key(g, &c, 0, 2, "Esc", "\033", K_TEXT, FALSE);
    add_chars(g, &c, 0, layer_sym ? "!@#$%^&*()" : "1234567890");
    add_key(g, &c, 0, 4, "⌫", "\177", K_TEXT, FALSE);
    c = 0;
    add_key(g, &c, 1, 3, "Tab", "\t", K_TEXT, FALSE);
    add_chars(g, &c, 1, layer_sym ? "`~-_=+[]{}" : "qwertyuiop");
    add_key(g, &c, 1, 3, "|", "|", K_TEXT, FALSE);
    c = 0;
    add_key(g, &c, 2, 3, "Ctrl", NULL, K_CTRL, mod_ctrl);
    add_chars(g, &c, 2, layer_sym ? "\\;:'\",.<>" : "asdfghjkl");
    add_key(g, &c, 2, 5, "Enter", "\r", K_TEXT, FALSE);
    c = 0;
    add_key(g, &c, 3, 4, "Shift", NULL, K_SHIFT, mod_shift);
    add_chars(g, &c, 3, layer_sym ? "?/€§°×÷" : "zxcvbnm");
    add_chars(g, &c, 3, ".-/");
    add_key(g, &c, 3, 2, "↑", "\033[A", K_TEXT, FALSE);
    c = 0;
    add_key(g, &c, 4, 3, "ČŠŘ", NULL, K_CZ, mod_cz);
    add_key(g, &c, 4, 3, "#+=", NULL, K_SYM, layer_sym);
    add_key(g, &c, 4, 14, "mezera", " ", K_TEXT, FALSE);
    add_key(g, &c, 4, 2, "←", "\033[D", K_TEXT, FALSE);
    add_key(g, &c, 4, 2, "↓", "\033[B", K_TEXT, FALSE);
    add_key(g, &c, 4, 2, "→", "\033[C", K_TEXT, FALSE);
    pack(kbd, g, TRUE);
    gtk_widget_show_all(kbd);
}

/* ---------- stranky ---------- */
static GtkWidget *stat_page(void) {
    GtkWidget *p = cls(gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 16), "page");
    gtk_container_set_border_width(GTK_CONTAINER(p), 14);
    /* GIF hledame ve slozce GIF vedle programu, at je spusten odkudkoli */
    char *exe = g_file_read_link("/proc/self/exe", NULL);
    char *dir = g_path_get_dirname(exe ? exe : ".");
    char *gif = g_build_filename(dir, "GIF", "postava.gif", NULL);
    g_free(exe);
    g_free(dir);
    GtkWidget *img = g_file_test(gif, G_FILE_TEST_EXISTS)
        ? gtk_image_new_from_file(gif) : gtk_label_new("chybí GIF/postava.gif");
    g_free(gif);
    pack(p, img, TRUE);
    GtkWidget *box = cls(gtk_box_new(GTK_ORIENTATION_VERTICAL, 6), "boxed");
    gtk_widget_set_valign(box, GTK_ALIGN_CENTER);
    for (guint i = 0; i < G_N_ELEMENTS(STATS); i++) {
        pack(box, label(STATS[i][0], "dim"), FALSE);
        pack(box, label(STATS[i][1], "title"), FALSE);
    }
    pack(p, box, FALSE);
    return p;
}

static void select_mode(int i) {
    selected = i;
    for (int n = 0; n < N_MODES; n++) set_cls(mode_buttons[n], "selected", n == i);
    gtk_label_set_text(GTK_LABEL(mode_title), MODES[i][0]);
    gtk_label_set_text(GTK_LABEL(mode_desc), MODES[i][1]);
    gtk_button_set_label(GTK_BUTTON(mode_action), active[i] ? "DEAKTIVOVAT" : "AKTIVOVAT");
    gtk_widget_show(mode_action);
}
static void on_mode(GtkButton *b, gpointer i) { (void)b; select_mode(GPOINTER_TO_INT(i)); }
static void on_toggle_mode(void) {
    /* sem pozdeji doplnime skutecnou akci modu */
    active[selected] = !active[selected];
    select_mode(selected);
}

static GtkWidget *modes_page(void) {
    GtkWidget *p = cls(gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 14), "page");
    gtk_container_set_border_width(GTK_CONTAINER(p), 12);
    GtkWidget *names = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6);
    for (int i = 0; i < N_MODES; i++) {
        mode_buttons[i] = button(MODES[i][0], G_CALLBACK(on_mode), GINT_TO_POINTER(i), "item");
        gtk_widget_set_size_request(mode_buttons[i], 180, -1);
        pack(names, mode_buttons[i], FALSE);
    }
    pack(p, names, FALSE);
    GtkWidget *d = cls(gtk_box_new(GTK_ORIENTATION_VERTICAL, 10), "boxed");
    mode_title = label("VYBER MOD", "title");
    mode_desc = label("Klepni na název vlevo.", NULL);
    gtk_label_set_line_wrap(GTK_LABEL(mode_desc), TRUE);
    gtk_label_set_max_width_chars(GTK_LABEL(mode_desc), 30);
    mode_action = button("AKTIVOVAT", G_CALLBACK(on_toggle_mode), NULL, "outlined");
    gtk_widget_set_no_show_all(mode_action, TRUE);
    pack(d, mode_title, FALSE);
    pack(d, mode_desc, FALSE);
    gtk_box_pack_end(GTK_BOX(d), mode_action, FALSE, FALSE, 0);
    pack(p, d, TRUE);
    return p;
}

static void show_page(int n);
static gboolean close_console(gpointer d) {
    if (page == CONSOLE && d == term) show_page(STAT);
    return G_SOURCE_REMOVE;
}
static void on_shell_exit(VteTerminal *t) { g_idle_add(close_console, t); }

static GtkWidget *console_page(void) {
    GtkWidget *p = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    term = vte_terminal_new();
    GdkRGBA fg, bg;
    gdk_rgba_parse(&fg, "#33ff66");
    gdk_rgba_parse(&bg, "#000000");
    vte_terminal_set_colors(VTE_TERMINAL(term), &fg, &bg, NULL, 0);
    vte_terminal_set_scrollback_lines(VTE_TERMINAL(term), 300);
    g_signal_connect(term, "child-exited", G_CALLBACK(on_shell_exit), NULL);
    const char *shell = g_getenv("SHELL");
    char *argv[] = {(char *)(shell ? shell : "/bin/bash"), NULL};
    vte_terminal_spawn_async(VTE_TERMINAL(term), VTE_PTY_DEFAULT, g_get_home_dir(), argv,
                             NULL, G_SPAWN_DEFAULT, NULL, NULL, NULL, -1, NULL, NULL, NULL);
    pack(p, term, TRUE);
    kbd = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    pack(p, kbd, FALSE);
    return p;
}

static void show_page(int n) {
    if (n == page) return;
    GtkWidget *old = gtk_bin_get_child(GTK_BIN(content));
    page = n;
    if (old) {
        if (term) g_signal_handlers_disconnect_by_func(term, on_shell_exit, NULL);
        term = kbd = NULL;
        gtk_widget_destroy(old);   /* uvolni stranku, u konzole ukonci i shell */
    }
    mod_shift = mod_ctrl = mod_cz = layer_sym = 0;
    GtkWidget *p = n == STAT ? stat_page() : n == MODS ? modes_page() : console_page();
    gtk_container_add(GTK_CONTAINER(content), p);
    gtk_widget_show_all(p);
    for (int i = 0; i < N_PAGES; i++) set_cls(tabs[i], "selected", i == n);
    if (n == CONSOLE) gtk_widget_grab_focus(term);
}
static void on_tab(GtkButton *b, gpointer n) { (void)b; show_page(GPOINTER_TO_INT(n)); }

static void toggle_keyboard(void) {
    if (page != CONSOLE) show_page(CONSOLE);
    GList *keys = gtk_container_get_children(GTK_CONTAINER(kbd));
    if (keys) gtk_widget_destroy(keys->data);   /* schovat = zrusit */
    else build_keyboard();
    g_list_free(keys);
}

/* ---------- vypnuti ---------- */
static void close_popup(void) {
    if (popup) gtk_widget_destroy(popup);
    popup = NULL;
}
static void power_off(void) { g_spawn_command_line_async("systemctl poweroff", NULL); }

static void ask_off(void) {
    if (popup) return;
    popup = cls(gtk_event_box_new(), "shade");
    GtkWidget *box = cls(gtk_box_new(GTK_ORIENTATION_VERTICAL, 18), "popup");
    gtk_widget_set_halign(box, GTK_ALIGN_CENTER);
    gtk_widget_set_valign(box, GTK_ALIGN_CENTER);
    pack(box, label("! VAROVÁNÍ !", "title"), FALSE);
    pack(box, label("Opravdu chcete vypnout zařízení?", NULL), FALSE);
    GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 20);
    pack(row, button("ANO, VYPNOUT", G_CALLBACK(power_off), NULL, "outlined"), TRUE);
    pack(row, button("ZPĚT", G_CALLBACK(close_popup), NULL, "outlined"), TRUE);
    pack(box, row, FALSE);
    gtk_container_add(GTK_CONTAINER(popup), box);
    gtk_overlay_add_overlay(GTK_OVERLAY(overlay), popup);
    gtk_widget_show_all(popup);
}

static gboolean tick(gpointer d) {
    (void)d;
    char now[8];
    time_t t = time(NULL);
    strftime(now, sizeof now, "%H:%M", localtime(&t));
    if (strcmp(now, gtk_label_get_text(GTK_LABEL(clock_label))))
        gtk_label_set_text(GTK_LABEL(clock_label), now);
    return G_SOURCE_CONTINUE;
}

int main(int argc, char **argv) {
    g_set_prgname("panel");
    gtk_init(&argc, &argv);
    GtkCssProvider *css = gtk_css_provider_new();
    gtk_css_provider_load_from_data(css, CSS, -1, NULL);
    gtk_style_context_add_provider_for_screen(gdk_screen_get_default(),
        GTK_STYLE_PROVIDER(css), GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);

    GtkWidget *win = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_window_set_decorated(GTK_WINDOW(win), FALSE);
    gtk_window_set_default_size(GTK_WINDOW(win), 800, 480);
    g_signal_connect(win, "destroy", G_CALLBACK(gtk_main_quit), NULL);

    GtkWidget *root = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    GtkWidget *bar = cls(gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4), "topbar");
    const char *names[] = {"STAT", "MODES", "CONSOLE"};
    for (int i = 0; i < N_PAGES; i++) {
        tabs[i] = button(names[i], G_CALLBACK(on_tab), GINT_TO_POINTER(i), "tab");
        pack(bar, tabs[i], FALSE);
    }
    pack(bar, button("KEYBOARD", G_CALLBACK(toggle_keyboard), NULL, "tab"), FALSE);
    GtkWidget *off = button("OFF", G_CALLBACK(ask_off), NULL, "outlined");
    gtk_box_pack_end(GTK_BOX(bar), off, FALSE, FALSE, 0);
    clock_label = label("", NULL);
    gtk_box_pack_end(GTK_BOX(bar), clock_label, FALSE, FALSE, 8);
    pack(root, bar, FALSE);

    content = gtk_event_box_new();
    pack(root, content, TRUE);
    overlay = gtk_overlay_new();
    gtk_container_add(GTK_CONTAINER(overlay), root);
    gtk_container_add(GTK_CONTAINER(win), overlay);

    tick(NULL);
    g_timeout_add_seconds(1, tick, NULL);
    gtk_widget_show_all(win);
    show_page(STAT);
    gtk_main();
    return 0;
}
PANEL_C

echo "Kompiluji (na Zero 2 to chvíli potrvá)..."
gcc -Os -s -o ~/panel/panel ~/panel/panel.c $(pkg-config --cflags --libs vte-2.91)

mkdir -p ~/panel/GIF
if [ -f "$SRC/GIF/postava.gif" ]; then
  # zmenšení předem šetří paměť i procesor
  gifsicle --resize-fit 240x330 "$SRC/GIF/postava.gif" -o ~/panel/GIF/postava.gif
else
  echo "Pozor: chybí $SRC/GIF/postava.gif, na stránce STAT bude jen text."
fi

cat > ~/.config/labwc/rc.xml <<'EOF'
<?xml version="1.0"?>
<labwc_config>
  <windowRules>
    <windowRule identifier="panel" serverDecoration="no">
      <action name="Maximize"/>
    </windowRule>
  </windowRules>
</labwc_config>
EOF

echo 'NO_AT_BRIDGE=1 ~/panel/panel &' > ~/.config/labwc/autostart

touch ~/.profile
sed -i '/exec labwc/d; /kiosk\.sh/d' ~/.profile
echo 'if [ "$(tty)" = "/dev/tty1" ]; then exec labwc; fi' >> ~/.profile
sudo raspi-config nonint do_boot_behaviour B2

echo "Hotovo. Restartujte příkazem: sudo reboot"