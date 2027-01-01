/*
 * Minimal libgconf-2.so.4 compatibility shim.
 *
 * The 2019 CEF binary bundled with NetEase Cloud Music 1.2.0.3 has a hard
 * NEEDED entry on libgconf-2.so.4.  GConf has been removed by newer
 * distributions (for example Debian 13 and openSUSE Tumbleweed), so this shim
 * satisfies the dynamic loader and makes CEF's legacy GConf proxy fallback
 * report "no GConf settings".  CEF's preferred GIO/GSettings path remains
 * available.  Only the symbols imported by libcef.so are provided.
 *
 * Build:  cc -O2 -fPIC -shared -Wl,-soname,libgconf-2.so.4 -o libgconf-2.so.4 gconf_stub.c
 */

typedef int gboolean;
typedef int gint;
typedef unsigned int guint;
typedef char gchar;
typedef void *gpointer;

void *gconf_client_get_default(void)
{
    return 0;
}

gboolean gconf_client_add_dir(void *client, const gchar *dir, int preload, void **err)
{
    (void)client;
    (void)dir;
    (void)preload;
    (void)err;
    return 0;
}

void *gconf_client_get(void *client, const gchar *key, void **err)
{
    (void)client;
    (void)key;
    (void)err;
    return 0;
}

gint gconf_client_get_int(void *client, const gchar *key, void **err)
{
    (void)client;
    (void)key;
    (void)err;
    return 0;
}

void *gconf_client_get_list(void *client, const gchar *key, int list_type, void **err)
{
    (void)client;
    (void)key;
    (void)list_type;
    (void)err;
    return 0;
}

gchar *gconf_client_get_string(void *client, const gchar *key, void **err)
{
    (void)client;
    (void)key;
    (void)err;
    return 0;
}

guint gconf_client_notify_add(void *client, const gchar *namespace_section,
                              void *func, gpointer user_data, void *free_me, void **err)
{
    (void)client;
    (void)namespace_section;
    (void)func;
    (void)user_data;
    (void)free_me;
    (void)err;
    return 0;
}

void gconf_client_notify_remove(void *client, guint cnxn_id)
{
    (void)client;
    (void)cnxn_id;
}

gboolean gconf_client_remove_dir(void *client, const gchar *dir, void **err)
{
    (void)client;
    (void)dir;
    (void)err;
    return 1;
}

const gchar *gconf_entry_get_key(void *entry)
{
    (void)entry;
    return 0;
}

void *gconf_entry_get_value(void *entry)
{
    (void)entry;
    return 0;
}

void gconf_value_free(void *value)
{
    (void)value;
}

gboolean gconf_value_get_bool(const void *value)
{
    (void)value;
    return 0;
}

const gchar *gconf_value_get_string(const void *value)
{
    (void)value;
    return 0;
}
