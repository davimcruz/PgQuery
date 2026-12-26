#include <stdbool.h>

void pg_connect(const char *value, bool read_only);
void pg_query(unsigned long long identifier, const char *value, unsigned long limit, bool guarded);
void pg_cancel(void);
char * _Nullable pg_poll(void);
void pg_string_free(char * _Nullable value);

typedef void (*pg_notify_callback)(void);
void pg_set_notify(pg_notify_callback _Nullable callback);
