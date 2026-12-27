#include <errno.h>
#include <float.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <wctype.h>

static char out[1 << 14];
static size_t len;

static void line(const char *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    len += vsnprintf(out + len, sizeof out - len, fmt, args);
    va_end(args);
    out[len++] = '\n';
}

static int compare(const void *a, const void *b) {
    return *(const int *)a - *(const int *)b;
}

const char *c_test(void) {
    len = 0;
    // Integers and strings
    line("%d|%5d|%-5d|%05d|%+d|%.3d|%x|%#X|%#o", -1, 42, 7, -42, 3, 5, 255, 255, 8);
    line("%hhd|%lld|%zu|%llu", 300, -9000000000LL, (size_t)9, 18446744073709551615ull);
    line("%s|%5s|%-5s|%.2s|%c|%%|%*d", "hi", "hi", "hi", "hello", 'x', 4, 1);
    // Floats: ties to even on the exact value, every digit, both extremes
    line("%.0f %.0f %.2f %.2f %.20f", 0.5, 1.5, 2.675, 1.005, 0.1);
    line("%g %g %g %.3g %#g %e", 1e-5, 123456.0, 1234567.0, 9999.0, 1.0, 9.9999999e9);
    line("%.0f %g %.17g", 1e22, DBL_MAX, 5e-324);
    line("%a %.3a %f %F", 1.0, 0x1.30481p0, INFINITY, NAN);
    char small[5];
    int wanted = snprintf(small, sizeof small, "%s", "truncated");
    line("%d %s", wanted, small);
    // Parsing
    char *end;
    double d = strtod("  -1.5e3xyz", &end);
    line("%g %s", d, end);
    errno = 0;
    d = strtod("1e999", NULL);
    line("%g %d", d, errno == ERANGE);
    int i;
    unsigned u;
    char word[8], set[8];
    int read = sscanf("12, 0x1f 3.5 abc9-", "%d, %x %lf %7[a-z]%7s", &i, &u, &d, word, set);
    line("%d %d %u %g %s %s", read, i, u, d, word, set);
    // Zig's libc
    int values[] = {5, 3, 9, 1};
    qsort(values, 4, sizeof *values, compare);
    char *copy = strdup("heap");
    copy = realloc(copy, 4096);
    line("%d%d%d%d %s %d %d", values[0], values[1], values[2], values[3], copy, malloc(0xF0000000u) == NULL, errno == ENOMEM);
    free(copy);
    line("%.6f %.6f", pow(2, 0.5), atan2(1, -2));
    // Time: UTC, normalized
    time_t t = 951782400;
    struct tm *tm = gmtime(&t);
    line("%d-%02d-%02d %d %d", tm->tm_year + 1900, tm->tm_mon + 1, tm->tm_mday, tm->tm_wday, tm->tm_yday);
    struct tm late = {.tm_year = 124, .tm_mon = 14, .tm_mday = 35, .tm_hour = 30};
    line("%lld", (long long)mktime(&late));
    line("%d", fopen("nope", "r") == NULL && errno == ENOENT);
    line("%c%c %d%d%d%d", (int)towupper(L'a'), (int)towlower(L'Z'), !!iswupper(L'A'), !!iswupper(L'1'), !!iswlower(L'z'), !!iswspace(0x2003));
    out[len] = 0;
    return out;
}

void c_streams(void) {
    printf("one %d", 1);
    puts(" line");
    fprintf(stderr, "now %lld\npart", (long long)time(NULL));
    fflush(stderr);
}
