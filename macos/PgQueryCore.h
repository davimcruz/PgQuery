#include <stdbool.h>

void pg_connect(const char *value);
void pg_query(const char *value);
void pg_select_table(const char *value);
void pg_select_table_where(const char *value, const char *condition);
void pg_select_table_sorted(const char *value, const char *condition, const char *column, bool ascending);
char * _Nullable pg_poll(void);
void pg_string_free(char * _Nullable value);

typedef void (*pg_notify_callback)(void);
void pg_set_notify(pg_notify_callback _Nullable callback);
