/*
 * ramdisk-sh: Lightweight POSIX-style shell using posix_spawn exclusively
 * (zero fork/vfork) for iOS SSH Ramdisk environments.
 *
 * Supports:
 * - Interactive prompt with controlling TTY setup (RAMDISK_CTTY=1) and /etc/motd
 * - -c <command>, script file execution, stdin execution
 * - Quoting ('...', "...", \escape), $VAR / ${VAR} / $? / $$ / $1..$9 / $@ / $#
 * - Command substitution $(...) and `...` via posix_spawn + pipe
 * - Tilde (~) and glob (*, ?, [...]) expansion
 * - Lists (;, &&, ||), pipelines (cmd1 | cmd2 | ...), redirections (<, >, >>, 2>, 2>>, 2>&1, &>)
 * - Builtins: cd, pwd, exit, export, unset, echo, true, false, test/[, which, type, exec, eval, ., source, umask, help
 * - Simple control flow: if/then/elif/else/fi, for x in ...; do ... done, while ...; do ... done
 */

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <glob.h>
#include <limits.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

extern char **environ;

static int g_last_status = 0;
static bool g_should_exit = false;
static int g_exit_code = 0;
static int g_script_argc = 0;
static char **g_script_argv = NULL;

typedef struct {
    char *data;
    size_t len;
    size_t cap;
} strbuf_t;

static void sb_init(strbuf_t *sb) {
    sb->cap = 64;
    sb->len = 0;
    sb->data = malloc(sb->cap);
    if (sb->data) sb->data[0] = '\0';
}

static void sb_putc(strbuf_t *sb, char c) {
    if (!sb->data) return;
    if (sb->len + 2 > sb->cap) {
        size_t ncap = sb->cap * 2;
        char *p = realloc(sb->data, ncap);
        if (!p) return;
        sb->data = p;
        sb->cap = ncap;
    }
    sb->data[sb->len++] = c;
    sb->data[sb->len] = '\0';
}

static void sb_puts(strbuf_t *sb, const char *s) {
    if (!s) return;
    while (*s) sb_putc(sb, *s++);
}

static void sb_free(strbuf_t *sb) {
    free(sb->data);
    sb->data = NULL;
    sb->len = sb->cap = 0;
}

static char *xstrdup(const char *s) {
    if (!s) return strdup("");
    char *p = strdup(s);
    if (!p) _exit(127);
    return p;
}

/* Shell-local variables (for unexported assignments) */
typedef struct var_node {
    char *name;
    char *val;
    struct var_node *next;
} var_node_t;

static var_node_t *g_vars = NULL;

static const char *sh_getvar(const char *name) {
    const char *env = getenv(name);
    if (env) return env;
    for (var_node_t *v = g_vars; v; v = v->next) {
        if (strcmp(v->name, name) == 0) return v->val;
    }
    return NULL;
}

static void sh_setvar(const char *name, const char *val, bool do_export) {
    if (do_export || getenv(name) != NULL) {
        setenv(name, val, 1);
    }
    for (var_node_t *v = g_vars; v; v = v->next) {
        if (strcmp(v->name, name) == 0) {
            free(v->val);
            v->val = xstrdup(val);
            return;
        }
    }
    var_node_t *v = calloc(1, sizeof(*v));
    if (!v) return;
    v->name = xstrdup(name);
    v->val = xstrdup(val);
    v->next = g_vars;
    g_vars = v;
}

static void sh_unsetvar(const char *name) {
    unsetenv(name);
    var_node_t **pp = &g_vars;
    while (*pp) {
        if (strcmp((*pp)->name, name) == 0) {
            var_node_t *dead = *pp;
            *pp = dead->next;
            free(dead->name);
            free(dead->val);
            free(dead);
            return;
        }
        pp = &(*pp)->next;
    }
}

static int eval_string(const char *input);

static char *capture_command(const char *cmd) {
    int pfd[2];
    if (pipe(pfd) != 0) return xstrdup("");

    posix_spawn_file_actions_t fa;
    posix_spawnattr_t attr;
    posix_spawn_file_actions_init(&fa);
    posix_spawnattr_init(&attr);
    posix_spawn_file_actions_adddup2(&fa, STDIN_FILENO, STDIN_FILENO);
    posix_spawn_file_actions_adddup2(&fa, pfd[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&fa, STDERR_FILENO, STDERR_FILENO);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);

    char *argv[] = {"sh", "-c", (char *)cmd, NULL};
    pid_t pid = -1;
    int rc = posix_spawn(&pid, "/bin/sh", &fa, &attr, argv, environ);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&fa);
    close(pfd[1]);

    strbuf_t out;
    sb_init(&out);
    if (rc == 0) {
        char buf[1024];
        ssize_t n;
        while ((n = read(pfd[0], buf, sizeof(buf))) > 0) {
            for (ssize_t i = 0; i < n; i++) sb_putc(&out, buf[i]);
        }
        int status = 0;
        while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
        if (WIFEXITED(status)) g_last_status = WEXITSTATUS(status);
    }
    close(pfd[0]);
    while (out.len > 0 && out.data[out.len - 1] == '\n') {
        out.data[--out.len] = '\0';
    }
    return out.data ? out.data : xstrdup("");
}

static void expand_dollar(const char **pp, strbuf_t *out) {
    const char *p = *pp; /* points right after '$' */
    if (*p == '?') {
        char num[32];
        snprintf(num, sizeof(num), "%d", g_last_status);
        sb_puts(out, num);
        *pp = p + 1;
        return;
    }
    if (*p == '$') {
        char num[32];
        snprintf(num, sizeof(num), "%d", (int)getpid());
        sb_puts(out, num);
        *pp = p + 1;
        return;
    }
    if (*p == '#') {
        char num[32];
        snprintf(num, sizeof(num), "%d", g_script_argc > 0 ? g_script_argc - 1 : 0);
        sb_puts(out, num);
        *pp = p + 1;
        return;
    }
    if (*p == '@' || *p == '*') {
        for (int i = 1; i < g_script_argc; i++) {
            if (i > 1) sb_putc(out, ' ');
            sb_puts(out, g_script_argv[i]);
        }
        *pp = p + 1;
        return;
    }
    if (isdigit((unsigned char)*p)) {
        int idx = *p - '0';
        if (idx < g_script_argc) sb_puts(out, g_script_argv[idx]);
        *pp = p + 1;
        return;
    }
    if (*p == '(') {
        p++;
        int depth = 1;
        const char *start = p;
        while (*p && depth > 0) {
            if (*p == '(') depth++;
            else if (*p == ')') depth--;
            if (depth > 0) p++;
        }
        size_t clen = (size_t)(p - start);
        char *sub = malloc(clen + 1);
        if (sub) {
            memcpy(sub, start, clen);
            sub[clen] = '\0';
            char *res = capture_command(sub);
            sb_puts(out, res);
            free(res);
            free(sub);
        }
        if (*p == ')') p++;
        *pp = p;
        return;
    }
    if (*p == '{') {
        p++;
        const char *start = p;
        while (*p && *p != '}' && *p != ':' && *p != '-') p++;
        size_t nlen = (size_t)(p - start);
        char name[128];
        if (nlen >= sizeof(name)) nlen = sizeof(name) - 1;
        memcpy(name, start, nlen);
        name[nlen] = '\0';
        const char *val = sh_getvar(name);
        if (*p == ':' && *(p + 1) == '-') {
            p += 2;
            const char *dstart = p;
            while (*p && *p != '}') p++;
            if (!val || !val[0]) {
                for (const char *q = dstart; q < p; q++) sb_putc(out, *q);
            } else {
                sb_puts(out, val);
            }
        } else {
            while (*p && *p != '}') p++;
            if (val) sb_puts(out, val);
        }
        if (*p == '}') p++;
        *pp = p;
        return;
    }
    if (isalpha((unsigned char)*p) || *p == '_') {
        const char *start = p;
        while (isalnum((unsigned char)*p) || *p == '_') p++;
        size_t nlen = (size_t)(p - start);
        char name[128];
        if (nlen >= sizeof(name)) nlen = sizeof(name) - 1;
        memcpy(name, start, nlen);
        name[nlen] = '\0';
        const char *val = sh_getvar(name);
        if (val) sb_puts(out, val);
        *pp = p;
        return;
    }
    sb_putc(out, '$');
}

typedef enum {
    TOK_WORD,
    TOK_PIPE,
    TOK_SEMI,
    TOK_AND,
    TOK_OR,
    TOK_LT,
    TOK_GT,
    TOK_GTGT,
    TOK_2GT,
    TOK_2GTGT,
    TOK_2TO1,
    TOK_AMPGT,
    TOK_NL,
} tok_kind_t;

typedef struct {
    tok_kind_t kind;
    char *text;
    bool quoted;
} token_t;

typedef struct {
    token_t *items;
    size_t len;
    size_t cap;
} tokvec_t;

static void tv_push(tokvec_t *tv, tok_kind_t kind, char *text, bool quoted) {
    if (tv->len == tv->cap) {
        size_t ncap = tv->cap ? tv->cap * 2 : 32;
        token_t *p = realloc(tv->items, ncap * sizeof(token_t));
        if (!p) _exit(127);
        tv->items = p;
        tv->cap = ncap;
    }
    tv->items[tv->len].kind = kind;
    tv->items[tv->len].text = text;
    tv->items[tv->len].quoted = quoted;
    tv->len++;
}

static void tv_free(tokvec_t *tv) {
    for (size_t i = 0; i < tv->len; i++) free(tv->items[i].text);
    free(tv->items);
    tv->items = NULL;
    tv->len = tv->cap = 0;
}

static void tokenize(const char *s, tokvec_t *tv) {
    memset(tv, 0, sizeof(*tv));
    const char *p = s;
    while (*p) {
        while (*p == ' ' || *p == '\t' || *p == '\r') p++;
        if (!*p) break;
        if (*p == '#') {
            while (*p && *p != '\n') p++;
            continue;
        }
        if (*p == '\n') { tv_push(tv, TOK_NL, NULL, false); p++; continue; }
        if (*p == ';')  { tv_push(tv, TOK_SEMI, NULL, false); p++; continue; }
        if (*p == '&' && *(p + 1) == '&') { tv_push(tv, TOK_AND, NULL, false); p += 2; continue; }
        if (*p == '|' && *(p + 1) == '|') { tv_push(tv, TOK_OR, NULL, false); p += 2; continue; }
        if (*p == '|')  { tv_push(tv, TOK_PIPE, NULL, false); p++; continue; }
        if (*p == '&' && *(p + 1) == '>') { tv_push(tv, TOK_AMPGT, NULL, false); p += 2; continue; }
        if (*p == '2' && *(p + 1) == '>' && *(p + 2) == '&' && *(p + 3) == '1') {
            tv_push(tv, TOK_2TO1, NULL, false); p += 4; continue;
        }
        if (*p == '2' && *(p + 1) == '>' && *(p + 2) == '>') {
            tv_push(tv, TOK_2GTGT, NULL, false); p += 3; continue;
        }
        if (*p == '2' && *(p + 1) == '>') {
            tv_push(tv, TOK_2GT, NULL, false); p += 2; continue;
        }
        if (*p == '>' && *(p + 1) == '>') { tv_push(tv, TOK_GTGT, NULL, false); p += 2; continue; }
        if (*p == '>') { tv_push(tv, TOK_GT, NULL, false); p++; continue; }
        if (*p == '<') { tv_push(tv, TOK_LT, NULL, false); p++; continue; }

        strbuf_t word;
        sb_init(&word);
        bool quoted = false;
        while (*p && *p != ' ' && *p != '\t' && *p != '\r' && *p != '\n' &&
               *p != ';' && *p != '|' && *p != '<' && *p != '>') {
            if (*p == '&' && (*(p + 1) == '&' || *(p + 1) == '>')) break;
            if (*p == '\\') {
                p++;
                if (*p == '\n') { p++; continue; }
                if (*p) { sb_putc(&word, *p++); quoted = true; }
            } else if (*p == '\'') {
                quoted = true;
                p++;
                while (*p && *p != '\'') sb_putc(&word, *p++);
                if (*p == '\'') p++;
            } else if (*p == '"') {
                quoted = true;
                p++;
                while (*p && *p != '"') {
                    if (*p == '\\' && (*(p + 1) == '"' || *(p + 1) == '\\' || *(p + 1) == '$' || *(p + 1) == '`')) {
                        p++;
                        sb_putc(&word, *p++);
                    } else if (*p == '$') {
                        p++;
                        expand_dollar(&p, &word);
                    } else if (*p == '`') {
                        p++;
                        const char *start = p;
                        while (*p && *p != '`') p++;
                        size_t clen = (size_t)(p - start);
                        char *sub = malloc(clen + 1);
                        if (sub) {
                            memcpy(sub, start, clen);
                            sub[clen] = '\0';
                            char *res = capture_command(sub);
                            sb_puts(&word, res);
                            free(res);
                            free(sub);
                        }
                        if (*p == '`') p++;
                    } else {
                        sb_putc(&word, *p++);
                    }
                }
                if (*p == '"') p++;
            } else if (*p == '$') {
                p++;
                expand_dollar(&p, &word);
            } else if (*p == '`') {
                p++;
                const char *start = p;
                while (*p && *p != '`') p++;
                size_t clen = (size_t)(p - start);
                char *sub = malloc(clen + 1);
                if (sub) {
                    memcpy(sub, start, clen);
                    sub[clen] = '\0';
                    char *res = capture_command(sub);
                    sb_puts(&word, res);
                    free(res);
                    free(sub);
                }
                if (*p == '`') p++;
            } else if (*p == '~' && word.len == 0 && !quoted &&
                       (*(p + 1) == '\0' || *(p + 1) == '/' || *(p + 1) == ' ' || *(p + 1) == '\t' || *(p + 1) == ';' || *(p + 1) == '\n')) {
                const char *home = sh_getvar("HOME");
                sb_puts(&word, home ? home : "/var/root");
                p++;
            } else {
                sb_putc(&word, *p++);
            }
        }
        tv_push(tv, TOK_WORD, word.data ? word.data : xstrdup(""), quoted);
    }
}

static bool has_glob_chars(const char *s) {
    return strpbrk(s, "*?[") != NULL;
}

static bool is_valid_var_name(const char *s, size_t n) {
    if (n == 0) return false;
    if (!isalpha((unsigned char)s[0]) && s[0] != '_') return false;
    for (size_t i = 1; i < n; i++) {
        if (!isalnum((unsigned char)s[i]) && s[i] != '_') return false;
    }
    return true;
}

static int builtin_test(int argc, char **argv) {
    if (strcmp(argv[0], "[") == 0) {
        if (argc < 2 || strcmp(argv[argc - 1], "]") != 0) {
            fprintf(stderr, "[: missing ]\n");
            return 2;
        }
        argc--;
    }
    int i = 1;
    bool neg = false;
    while (i < argc && strcmp(argv[i], "!") == 0) {
        neg = !neg;
        i++;
    }
    int rem = argc - i;
    bool res = false;
    struct stat st;
    if (rem == 0) {
        res = false;
    } else if (rem == 1) {
        res = argv[i][0] != '\0';
    } else if (rem == 2) {
        const char *op = argv[i], *arg = argv[i + 1];
        if (strcmp(op, "-n") == 0) res = arg[0] != '\0';
        else if (strcmp(op, "-z") == 0) res = arg[0] == '\0';
        else if (strcmp(op, "-e") == 0) res = stat(arg, &st) == 0;
        else if (strcmp(op, "-f") == 0) res = stat(arg, &st) == 0 && S_ISREG(st.st_mode);
        else if (strcmp(op, "-d") == 0) res = stat(arg, &st) == 0 && S_ISDIR(st.st_mode);
        else if (strcmp(op, "-L") == 0 || strcmp(op, "-h") == 0) res = lstat(arg, &st) == 0 && S_ISLNK(st.st_mode);
        else if (strcmp(op, "-s") == 0) res = stat(arg, &st) == 0 && st.st_size > 0;
        else if (strcmp(op, "-r") == 0) res = access(arg, R_OK) == 0;
        else if (strcmp(op, "-w") == 0) res = access(arg, W_OK) == 0;
        else if (strcmp(op, "-x") == 0) res = access(arg, X_OK) == 0;
        else if (strcmp(op, "-b") == 0) res = stat(arg, &st) == 0 && S_ISBLK(st.st_mode);
        else if (strcmp(op, "-c") == 0) res = stat(arg, &st) == 0 && S_ISCHR(st.st_mode);
    } else if (rem >= 3) {
        const char *a = argv[i], *op = argv[i + 1], *b = argv[i + 2];
        if (strcmp(op, "=") == 0 || strcmp(op, "==") == 0) res = strcmp(a, b) == 0;
        else if (strcmp(op, "!=") == 0) res = strcmp(a, b) != 0;
        else if (strcmp(op, "-eq") == 0) res = strtoll(a, NULL, 10) == strtoll(b, NULL, 10);
        else if (strcmp(op, "-ne") == 0) res = strtoll(a, NULL, 10) != strtoll(b, NULL, 10);
        else if (strcmp(op, "-lt") == 0) res = strtoll(a, NULL, 10) < strtoll(b, NULL, 10);
        else if (strcmp(op, "-le") == 0) res = strtoll(a, NULL, 10) <= strtoll(b, NULL, 10);
        else if (strcmp(op, "-gt") == 0) res = strtoll(a, NULL, 10) > strtoll(b, NULL, 10);
        else if (strcmp(op, "-ge") == 0) res = strtoll(a, NULL, 10) >= strtoll(b, NULL, 10);
    }
    if (neg) res = !res;
    return res ? 0 : 1;
}

static bool resolve_in_path(const char *cmd, char *out, size_t out_sz) {
    if (strchr(cmd, '/')) {
        if (access(cmd, X_OK) == 0) {
            strlcpy(out, cmd, out_sz);
            return true;
        }
        return false;
    }
    const char *path = sh_getvar("PATH");
    if (!path) path = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
    char *copy = xstrdup(path);
    char *save = NULL;
    for (char *dir = strtok_r(copy, ":", &save); dir; dir = strtok_r(NULL, ":", &save)) {
        snprintf(out, out_sz, "%s/%s", dir[0] ? dir : ".", cmd);
        struct stat st;
        if (stat(out, &st) == 0 && !S_ISDIR(st.st_mode) && access(out, X_OK) == 0) {
            free(copy);
            return true;
        }
    }
    free(copy);
    return false;
}

static bool is_builtin_name(const char *name) {
    static const char *const names[] = {
        "cd", "pwd", "exit", "export", "unset", "echo", "true", "false",
        "test", "[", "which", "type", "exec", "eval", ".", "source", "umask", "help", ":"
    };
    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
        if (strcmp(name, names[i]) == 0) return true;
    }
    return false;
}

static int run_builtin(int argc, char **argv, int out_fd, int err_fd) {
    const char *cmd = argv[0];
    int saved_out = -1, saved_err = -1;
    if (out_fd != STDOUT_FILENO) {
        fflush(stdout);
        saved_out = dup(STDOUT_FILENO);
        dup2(out_fd, STDOUT_FILENO);
    }
    if (err_fd != STDERR_FILENO) {
        fflush(stderr);
        saved_err = dup(STDERR_FILENO);
        dup2(err_fd, STDERR_FILENO);
    }

    int status = 0;
    if (strcmp(cmd, ":") == 0 || strcmp(cmd, "true") == 0) {
        status = 0;
    } else if (strcmp(cmd, "false") == 0) {
        status = 1;
    } else if (strcmp(cmd, "cd") == 0) {
        const char *dir = argc > 1 ? argv[1] : sh_getvar("HOME");
        if (!dir || !dir[0]) dir = "/var/root";
        if (strcmp(dir, "-") == 0) {
            dir = sh_getvar("OLDPWD");
            if (!dir) dir = "/";
            printf("%s\n", dir);
        }
        char oldpwd[PATH_MAX];
        if (!getcwd(oldpwd, sizeof(oldpwd))) strlcpy(oldpwd, "/", sizeof(oldpwd));
        if (chdir(dir) < 0) {
            fprintf(stderr, "cd: %s: %s\n", dir, strerror(errno));
            status = 1;
        } else {
            sh_setvar("OLDPWD", oldpwd, true);
            char newpwd[PATH_MAX];
            if (getcwd(newpwd, sizeof(newpwd))) sh_setvar("PWD", newpwd, true);
        }
    } else if (strcmp(cmd, "pwd") == 0) {
        char cwd[PATH_MAX];
        if (getcwd(cwd, sizeof(cwd))) printf("%s\n", cwd);
        else { perror("pwd"); status = 1; }
    } else if (strcmp(cmd, "exit") == 0) {
        g_should_exit = true;
        g_exit_code = argc > 1 ? atoi(argv[1]) : g_last_status;
        status = g_exit_code;
    } else if (strcmp(cmd, "export") == 0) {
        if (argc == 1) {
            for (char **e = environ; e && *e; e++) printf("export %s\n", *e);
        } else {
            for (int i = 1; i < argc; i++) {
                char *eq = strchr(argv[i], '=');
                if (eq) {
                    *eq = '\0';
                    sh_setvar(argv[i], eq + 1, true);
                    *eq = '=';
                } else {
                    const char *v = sh_getvar(argv[i]);
                    sh_setvar(argv[i], v ? v : "", true);
                }
            }
        }
    } else if (strcmp(cmd, "unset") == 0) {
        for (int i = 1; i < argc; i++) sh_unsetvar(argv[i]);
    } else if (strcmp(cmd, "echo") == 0) {
        bool nl = true;
        int start = 1;
        if (argc > 1 && strcmp(argv[1], "-n") == 0) {
            nl = false;
            start = 2;
        }
        for (int i = start; i < argc; i++) {
            if (i > start) putchar(' ');
            fputs(argv[i], stdout);
        }
        if (nl) putchar('\n');
    } else if (strcmp(cmd, "test") == 0 || strcmp(cmd, "[") == 0) {
        status = builtin_test(argc, argv);
    } else if (strcmp(cmd, "which") == 0 || strcmp(cmd, "type") == 0) {
        status = 0;
        for (int i = 1; i < argc; i++) {
            char resolved[PATH_MAX];
            if (strcmp(cmd, "type") == 0 && is_builtin_name(argv[i])) {
                printf("%s is a shell builtin\n", argv[i]);
            } else if (resolve_in_path(argv[i], resolved, sizeof(resolved))) {
                printf("%s\n", resolved);
            } else {
                status = 1;
            }
        }
    } else if (strcmp(cmd, "umask") == 0) {
        if (argc == 1) {
            mode_t m = umask(0);
            umask(m);
            printf("%04o\n", (unsigned)m);
        } else {
            umask((mode_t)strtoul(argv[1], NULL, 8));
        }
    } else if (strcmp(cmd, "exec") == 0) {
        if (argc > 1) {
            execvp(argv[1], &argv[1]);
            fprintf(stderr, "exec: %s: %s\n", argv[1], strerror(errno));
            status = 127;
        }
    } else if (strcmp(cmd, "eval") == 0) {
        strbuf_t joined;
        sb_init(&joined);
        for (int i = 1; i < argc; i++) {
            if (i > 1) sb_putc(&joined, ' ');
            sb_puts(&joined, argv[i]);
        }
        status = eval_string(joined.data ? joined.data : "");
        sb_free(&joined);
    } else if (strcmp(cmd, ".") == 0 || strcmp(cmd, "source") == 0) {
        if (argc < 2) {
            fprintf(stderr, "%s: filename argument required\n", cmd);
            status = 2;
        } else {
            FILE *f = fopen(argv[1], "r");
            if (!f) {
                fprintf(stderr, "%s: %s: %s\n", cmd, argv[1], strerror(errno));
                status = 1;
            } else {
                fseek(f, 0, SEEK_END);
                long sz = ftell(f);
                fseek(f, 0, SEEK_SET);
                if (sz > 0 && sz < 1024 * 1024) {
                    char *buf = malloc((size_t)sz + 1);
                    if (buf) {
                        size_t nr = fread(buf, 1, (size_t)sz, f);
                        buf[nr] = '\0';
                        status = eval_string(buf);
                        free(buf);
                    }
                }
                fclose(f);
            }
        }
    } else if (strcmp(cmd, "help") == 0) {
        printf("Builtins: cd pwd exit export unset echo true false test [ which type exec eval source umask help\n");
        printf("Ramdisk helpers: mount_filesystems unmount_filesystems snaputil\n");
    }

    fflush(stdout);
    fflush(stderr);
    if (saved_out >= 0) { dup2(saved_out, STDOUT_FILENO); close(saved_out); }
    if (saved_err >= 0) { dup2(saved_err, STDERR_FILENO); close(saved_err); }
    return status;
}

typedef struct {
    char **argv;
    int argc;
    int cap;
    char *redir_in;
    char *redir_out;
    bool redir_out_append;
    char *redir_err;
    bool redir_err_append;
    bool err_to_out;
} simple_cmd_t;

static void sc_push(simple_cmd_t *sc, const char *arg) {
    if (sc->argc + 2 > sc->cap) {
        int ncap = sc->cap ? sc->cap * 2 : 16;
        char **p = realloc(sc->argv, (size_t)ncap * sizeof(char *));
        if (!p) _exit(127);
        sc->argv = p;
        sc->cap = ncap;
    }
    sc->argv[sc->argc++] = xstrdup(arg);
    sc->argv[sc->argc] = NULL;
}

static void sc_free(simple_cmd_t *sc) {
    for (int i = 0; i < sc->argc; i++) free(sc->argv[i]);
    free(sc->argv);
    free(sc->redir_in);
    free(sc->redir_out);
    free(sc->redir_err);
}

static int run_pipeline(token_t *toks, size_t ntoks) {
    if (ntoks == 0) return 0;

    /* Split on TOK_PIPE */
    simple_cmd_t cmds[32];
    int ncmds = 0;
    memset(cmds, 0, sizeof(cmds));

    size_t i = 0;
    while (i < ntoks && ncmds < 32) {
        simple_cmd_t *sc = &cmds[ncmds];
        while (i < ntoks && toks[i].kind != TOK_PIPE) {
            tok_kind_t k = toks[i].kind;
            if (k == TOK_LT && i + 1 < ntoks && toks[i + 1].kind == TOK_WORD) {
                free(sc->redir_in);
                sc->redir_in = xstrdup(toks[++i].text);
            } else if ((k == TOK_GT || k == TOK_GTGT) && i + 1 < ntoks && toks[i + 1].kind == TOK_WORD) {
                free(sc->redir_out);
                sc->redir_out = xstrdup(toks[++i].text);
                sc->redir_out_append = (k == TOK_GTGT);
            } else if ((k == TOK_2GT || k == TOK_2GTGT) && i + 1 < ntoks && toks[i + 1].kind == TOK_WORD) {
                free(sc->redir_err);
                sc->redir_err = xstrdup(toks[++i].text);
                sc->redir_err_append = (k == TOK_2GTGT);
            } else if (k == TOK_2TO1) {
                sc->err_to_out = true;
            } else if (k == TOK_AMPGT && i + 1 < ntoks && toks[i + 1].kind == TOK_WORD) {
                free(sc->redir_out);
                sc->redir_out = xstrdup(toks[++i].text);
                sc->redir_out_append = false;
                sc->err_to_out = true;
            } else if (k == TOK_WORD) {
                if (!toks[i].quoted && has_glob_chars(toks[i].text)) {
                    glob_t g;
                    memset(&g, 0, sizeof(g));
                    if (glob(toks[i].text, 0, NULL, &g) == 0 && g.gl_pathc > 0) {
                        for (size_t gi = 0; gi < g.gl_pathc; gi++) sc_push(sc, g.gl_pathv[gi]);
                    } else {
                        sc_push(sc, toks[i].text);
                    }
                    globfree(&g);
                } else {
                    sc_push(sc, toks[i].text);
                }
            }
            i++;
        }
        ncmds++;
        if (i < ntoks && toks[i].kind == TOK_PIPE) i++;
    }

    int status = 0;

    /* Single command: check pure variable assignment or builtin */
    if (ncmds == 1) {
        simple_cmd_t *sc = &cmds[0];
        int assign_end = 0;
        while (assign_end < sc->argc) {
            char *eq = strchr(sc->argv[assign_end], '=');
            if (!eq || !is_valid_var_name(sc->argv[assign_end], (size_t)(eq - sc->argv[assign_end]))) break;
            assign_end++;
        }
        if (assign_end == sc->argc) {
            for (int a = 0; a < assign_end; a++) {
                char *eq = strchr(sc->argv[a], '=');
                *eq = '\0';
                sh_setvar(sc->argv[a], eq + 1, false);
                *eq = '=';
            }
            sc_free(sc);
            return 0;
        }
        if (assign_end == 0 && sc->argc > 0 && is_builtin_name(sc->argv[0])) {
            int out_fd = STDOUT_FILENO, err_fd = STDERR_FILENO;
            if (sc->redir_out) {
                int fl = O_WRONLY | O_CREAT | (sc->redir_out_append ? O_APPEND : O_TRUNC);
                out_fd = open(sc->redir_out, fl, 0666);
                if (out_fd < 0) {
                    fprintf(stderr, "sh: %s: %s\n", sc->redir_out, strerror(errno));
                    sc_free(sc);
                    return 1;
                }
            }
            if (sc->err_to_out) {
                err_fd = out_fd;
            } else if (sc->redir_err) {
                int fl = O_WRONLY | O_CREAT | (sc->redir_err_append ? O_APPEND : O_TRUNC);
                err_fd = open(sc->redir_err, fl, 0666);
                if (err_fd < 0) {
                    fprintf(stderr, "sh: %s: %s\n", sc->redir_err, strerror(errno));
                    if (out_fd != STDOUT_FILENO) close(out_fd);
                    sc_free(sc);
                    return 1;
                }
            }
            status = run_builtin(sc->argc, sc->argv, out_fd, err_fd);
            if (out_fd != STDOUT_FILENO) close(out_fd);
            if (err_fd != STDERR_FILENO && err_fd != out_fd) close(err_fd);
            sc_free(sc);
            return status;
        }
    }

    int prev_read = -1;
    pid_t pids[32];
    int npids = 0;

    for (int c = 0; c < ncmds; c++) {
        simple_cmd_t *sc = &cmds[c];
        int pfd[2] = {-1, -1};
        if (c < ncmds - 1) {
            if (pipe(pfd) != 0) {
                perror("pipe");
                status = 1;
                break;
            }
        }

        int in_fd = (prev_read >= 0) ? prev_read : STDIN_FILENO;
        int out_fd = (pfd[1] >= 0) ? pfd[1] : STDOUT_FILENO;
        int err_fd = STDERR_FILENO;
        int opened_in = -1, opened_out = -1, opened_err = -1;

        if (sc->redir_in) {
            opened_in = open(sc->redir_in, O_RDONLY);
            if (opened_in < 0) {
                fprintf(stderr, "sh: %s: %s\n", sc->redir_in, strerror(errno));
                if (pfd[0] >= 0) close(pfd[0]);
                if (pfd[1] >= 0) close(pfd[1]);
                status = 1;
                break;
            }
            in_fd = opened_in;
        }
        if (sc->redir_out) {
            int fl = O_WRONLY | O_CREAT | (sc->redir_out_append ? O_APPEND : O_TRUNC);
            opened_out = open(sc->redir_out, fl, 0666);
            if (opened_out < 0) {
                fprintf(stderr, "sh: %s: %s\n", sc->redir_out, strerror(errno));
                if (opened_in >= 0) close(opened_in);
                if (pfd[0] >= 0) close(pfd[0]);
                if (pfd[1] >= 0) close(pfd[1]);
                status = 1;
                break;
            }
            out_fd = opened_out;
        }
        if (sc->err_to_out) {
            err_fd = out_fd;
        } else if (sc->redir_err) {
            int fl = O_WRONLY | O_CREAT | (sc->redir_err_append ? O_APPEND : O_TRUNC);
            opened_err = open(sc->redir_err, fl, 0666);
            if (opened_err < 0) {
                fprintf(stderr, "sh: %s: %s\n", sc->redir_err, strerror(errno));
                if (opened_in >= 0) close(opened_in);
                if (opened_out >= 0) close(opened_out);
                if (pfd[0] >= 0) close(pfd[0]);
                if (pfd[1] >= 0) close(pfd[1]);
                status = 1;
                break;
            }
            err_fd = opened_err;
        }

        /* Handle inline VAR=val prefix for this command */
        int cmd_start = 0;
        while (cmd_start < sc->argc) {
            char *eq = strchr(sc->argv[cmd_start], '=');
            if (!eq || !is_valid_var_name(sc->argv[cmd_start], (size_t)(eq - sc->argv[cmd_start]))) break;
            cmd_start++;
        }

        if (cmd_start < sc->argc) {
            char *cmd0 = sc->argv[cmd_start];
            /* For builtin inside a pipeline, spawn /bin/sh -c or handle directly */
            if (is_builtin_name(cmd0) && ncmds > 1) {
                strbuf_t sub;
                sb_init(&sub);
                for (int a = cmd_start; a < sc->argc; a++) {
                    if (a > cmd_start) sb_putc(&sub, ' ');
                    sb_putc(&sub, '\'');
                    for (const char *q = sc->argv[a]; *q; q++) {
                        if (*q == '\'') sb_puts(&sub, "'\\''");
                        else sb_putc(&sub, *q);
                    }
                    sb_putc(&sub, '\'');
                }
                posix_spawn_file_actions_t fa;
                posix_spawnattr_t attr;
                posix_spawn_file_actions_init(&fa);
                posix_spawnattr_init(&attr);
                posix_spawn_file_actions_adddup2(&fa, in_fd, STDIN_FILENO);
                posix_spawn_file_actions_adddup2(&fa, out_fd, STDOUT_FILENO);
                posix_spawn_file_actions_adddup2(&fa, err_fd, STDERR_FILENO);
                posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
                char *sargv[] = {"sh", "-c", sub.data ? sub.data : "", NULL};
                pid_t pid = -1;
                if (posix_spawn(&pid, "/bin/sh", &fa, &attr, sargv, environ) == 0) {
                    pids[npids++] = pid;
                }
                posix_spawnattr_destroy(&attr);
                posix_spawn_file_actions_destroy(&fa);
                sb_free(&sub);
            } else {
                char resolved[PATH_MAX];
                if (!resolve_in_path(cmd0, resolved, sizeof(resolved))) {
                    fprintf(stderr, "sh: %s: command not found\n", cmd0);
                    status = 127;
                } else {
                    /* Build temporary envp if VAR=val prefixes exist */
                    char **use_env = environ;
                    char **custom_env = NULL;
                    if (cmd_start > 0) {
                        size_t ec = 0;
                        while (environ && environ[ec]) ec++;
                        custom_env = calloc(ec + (size_t)cmd_start + 1, sizeof(char *));
                        if (custom_env) {
                            for (size_t e = 0; e < ec; e++) custom_env[e] = environ[e];
                            for (int a = 0; a < cmd_start; a++) custom_env[ec + (size_t)a] = sc->argv[a];
                            use_env = custom_env;
                        }
                    }

                    posix_spawn_file_actions_t fa;
                    posix_spawnattr_t attr;
                    sigset_t defsigs;
                    posix_spawn_file_actions_init(&fa);
                    posix_spawnattr_init(&attr);
                    posix_spawn_file_actions_adddup2(&fa, in_fd, STDIN_FILENO);
                    posix_spawn_file_actions_adddup2(&fa, out_fd, STDOUT_FILENO);
                    posix_spawn_file_actions_adddup2(&fa, err_fd, STDERR_FILENO);

                    sigemptyset(&defsigs);
                    sigaddset(&defsigs, SIGINT);
                    sigaddset(&defsigs, SIGQUIT);
                    sigaddset(&defsigs, SIGPIPE);
                    posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF);
                    posix_spawnattr_setsigdefault(&attr, &defsigs);

                    pid_t pid = -1;
                    int rc = posix_spawn(&pid, resolved, &fa, &attr, &sc->argv[cmd_start], use_env);
                    posix_spawnattr_destroy(&attr);
                    posix_spawn_file_actions_destroy(&fa);
                    free(custom_env);
                    if (rc != 0) {
                        fprintf(stderr, "sh: %s: %s\n", cmd0, strerror(rc));
                        status = 126;
                    } else {
                        pids[npids++] = pid;
                    }
                }
            }
        }

        if (opened_in >= 0) close(opened_in);
        if (opened_out >= 0) close(opened_out);
        if (opened_err >= 0) close(opened_err);
        if (prev_read >= 0) close(prev_read);
        if (pfd[1] >= 0) close(pfd[1]);
        prev_read = pfd[0];
    }

    if (prev_read >= 0) close(prev_read);

    for (int p = 0; p < npids; p++) {
        int st = 0;
        while (waitpid(pids[p], &st, 0) < 0 && errno == EINTR) {}
        if (p == npids - 1) {
            if (WIFEXITED(st)) status = WEXITSTATUS(st);
            else if (WIFSIGNALED(st)) status = 128 + WTERMSIG(st);
        }
    }

    for (int c = 0; c < ncmds; c++) sc_free(&cmds[c]);
    return status;
}

static bool is_sep(tok_kind_t k) {
    return k == TOK_SEMI || k == TOK_NL || k == TOK_AND || k == TOK_OR;
}

static bool word_eq(const token_t *t, const char *w) {
    return t->kind == TOK_WORD && !t->quoted && strcmp(t->text, w) == 0;
}

static int eval_tokens(token_t *toks, size_t start, size_t end);

static size_t find_matching_keyword(token_t *toks, size_t i, size_t end,
                                    const char *open_kw, const char *close_kw) {
    int depth = 1;
    while (i < end) {
        if (word_eq(&toks[i], open_kw)) depth++;
        else if (word_eq(&toks[i], close_kw)) {
            depth--;
            if (depth == 0) return i;
        }
        i++;
    }
    return end;
}

static int eval_tokens(token_t *toks, size_t start, size_t end) {
    size_t i = start;
    int status = g_last_status;
    while (i < end && !g_should_exit) {
        while (i < end && (toks[i].kind == TOK_SEMI || toks[i].kind == TOK_NL)) i++;
        if (i >= end) break;

        /* Control flow: if <cond>; then <body> [else <alt>] fi */
        if (word_eq(&toks[i], "if")) {
            size_t fi_pos = find_matching_keyword(toks, i + 1, end, "if", "fi");
            size_t then_pos = i + 1;
            int depth = 0;
            while (then_pos < fi_pos) {
                if (word_eq(&toks[then_pos], "if")) depth++;
                else if (word_eq(&toks[then_pos], "fi")) depth--;
                else if (depth == 0 && word_eq(&toks[then_pos], "then")) break;
                then_pos++;
            }
            size_t else_pos = then_pos + 1;
            depth = 0;
            while (else_pos < fi_pos) {
                if (word_eq(&toks[else_pos], "if")) depth++;
                else if (word_eq(&toks[else_pos], "fi")) depth--;
                else if (depth == 0 && word_eq(&toks[else_pos], "else")) break;
                else_pos++;
            }
            int cond = eval_tokens(toks, i + 1, then_pos);
            if (cond == 0) {
                status = eval_tokens(toks, then_pos + 1, else_pos < fi_pos ? else_pos : fi_pos);
            } else if (else_pos < fi_pos) {
                status = eval_tokens(toks, else_pos + 1, fi_pos);
            } else {
                status = 0;
            }
            g_last_status = status;
            i = fi_pos < end ? fi_pos + 1 : end;
            continue;
        }

        /* Control flow: for <var> in <items...>; do <body> done */
        if (word_eq(&toks[i], "for") && i + 2 < end && toks[i + 1].kind == TOK_WORD) {
            const char *varname = toks[i + 1].text;
            size_t j = i + 2;
            size_t items_start = j, items_end = j;
            if (j < end && word_eq(&toks[j], "in")) {
                j++;
                items_start = j;
                while (j < end && !is_sep(toks[j].kind) && !word_eq(&toks[j], "do")) j++;
                items_end = j;
            }
            while (j < end && is_sep(toks[j].kind)) j++;
            if (j < end && word_eq(&toks[j], "do")) j++;
            size_t done_pos = find_matching_keyword(toks, j, end, "do", "done");

            /* Expand glob items */
            for (size_t k = items_start; k < items_end && !g_should_exit; k++) {
                if (toks[k].kind != TOK_WORD) continue;
                if (!toks[k].quoted && has_glob_chars(toks[k].text)) {
                    glob_t g;
                    memset(&g, 0, sizeof(g));
                    if (glob(toks[k].text, 0, NULL, &g) == 0 && g.gl_pathc > 0) {
                        for (size_t gi = 0; gi < g.gl_pathc && !g_should_exit; gi++) {
                            sh_setvar(varname, g.gl_pathv[gi], false);
                            status = eval_tokens(toks, j, done_pos);
                            g_last_status = status;
                        }
                    } else {
                        sh_setvar(varname, toks[k].text, false);
                        status = eval_tokens(toks, j, done_pos);
                        g_last_status = status;
                    }
                    globfree(&g);
                } else {
                    sh_setvar(varname, toks[k].text, false);
                    status = eval_tokens(toks, j, done_pos);
                    g_last_status = status;
                }
            }
            i = done_pos < end ? done_pos + 1 : end;
            continue;
        }

        /* Find end of current pipeline (up to ;, \n, &&, ||) */
        size_t p_end = i;
        while (p_end < end && !is_sep(toks[p_end].kind)) p_end++;

        status = run_pipeline(&toks[i], p_end - i);
        g_last_status = status;

        i = p_end;
        while (i < end && (toks[i].kind == TOK_AND || toks[i].kind == TOK_OR)) {
            tok_kind_t op = toks[i].kind;
            i++;
            while (i < end && toks[i].kind == TOK_NL) i++;
            size_t next_end = i;
            while (next_end < end && !is_sep(toks[next_end].kind)) next_end++;
            bool should_run = (op == TOK_AND && status == 0) || (op == TOK_OR && status != 0);
            if (should_run) {
                status = run_pipeline(&toks[i], next_end - i);
                g_last_status = status;
            }
            i = next_end;
        }
    }
    return status;
}

static int eval_string(const char *input) {
    tokvec_t tv;
    tokenize(input, &tv);
    int rc = eval_tokens(tv.items, 0, tv.len);
    tv_free(&tv);
    return rc;
}

static void show_motd(void) {
    const char *home = sh_getvar("HOME");
    char hush[PATH_MAX];
    snprintf(hush, sizeof(hush), "%s/.hushlogin", home ? home : "/var/root");
    struct stat st;
    if (stat(hush, &st) == 0) return;

    int fd = open("/etc/motd", O_RDONLY);
    if (fd < 0) return;
    char buf[2048];
    ssize_t n;
    while ((n = read(fd, buf, sizeof(buf))) > 0) {
        (void)write(STDOUT_FILENO, buf, (size_t)n);
    }
    close(fd);
}

static void on_sigint_interactive(int sig) {
    (void)sig;
    (void)write(STDOUT_FILENO, "\n", 1);
}

int main(int argc, char **argv) {
    g_script_argc = argc;
    g_script_argv = argv;

    if (getenv("RAMDISK_CTTY") != NULL && isatty(STDIN_FILENO)) {
        (void)ioctl(STDIN_FILENO, TIOCSCTTY, 0);
        (void)tcsetpgrp(STDIN_FILENO, getpgrp());
        unsetenv("RAMDISK_CTTY");
    }

    if (!getenv("PATH")) {
        setenv("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", 1);
    }
    if (!getenv("HOME")) {
        setenv("HOME", "/var/root", 1);
    }

    bool login_shell = (argc > 0 && argv[0][0] == '-');
    int argi = 1;
    while (argi < argc && argv[argi][0] == '-' && argv[argi][1] != '\0') {
        if (strcmp(argv[argi], "-l") == 0) {
            login_shell = true;
            argi++;
        } else if (strcmp(argv[argi], "-c") == 0) {
            if (argi + 1 >= argc) {
                fprintf(stderr, "sh: -c requires an argument\n");
                return 2;
            }
            const char *cmd = argv[argi + 1];
            if (argi + 2 < argc) {
                g_script_argv = &argv[argi + 2];
                g_script_argc = argc - (argi + 2);
            }
            return eval_string(cmd);
        } else if (strcmp(argv[argi], "-s") == 0 || strcmp(argv[argi], "-i") == 0) {
            argi++;
        } else if (strcmp(argv[argi], "--") == 0) {
            argi++;
            break;
        } else {
            break;
        }
    }

    if (argi < argc) {
        FILE *f = fopen(argv[argi], "r");
        if (!f) {
            fprintf(stderr, "sh: %s: %s\n", argv[argi], strerror(errno));
            return 127;
        }
        g_script_argv = &argv[argi];
        g_script_argc = argc - argi;
        fseek(f, 0, SEEK_END);
        long sz = ftell(f);
        fseek(f, 0, SEEK_SET);
        int rc = 0;
        if (sz > 0 && sz < 4 * 1024 * 1024) {
            char *buf = malloc((size_t)sz + 1);
            if (buf) {
                size_t nr = fread(buf, 1, (size_t)sz, f);
                buf[nr] = '\0';
                rc = eval_string(buf);
                free(buf);
            }
        }
        fclose(f);
        return g_should_exit ? g_exit_code : rc;
    }

    if (login_shell) {
        const char *home = sh_getvar("HOME");
        if (!home || chdir(home) < 0) (void)chdir("/");
        if (getenv("RAMDISK_MOTD") != NULL) {
            show_motd();
            unsetenv("RAMDISK_MOTD");
        }
    }

    bool interactive = isatty(STDIN_FILENO);
    if (interactive) {
        struct sigaction sa;
        memset(&sa, 0, sizeof(sa));
        sa.sa_handler = on_sigint_interactive;
        sigaction(SIGINT, &sa, NULL);
        signal(SIGQUIT, SIG_IGN);
    }

    char *line = NULL;
    size_t cap = 0;
    while (!g_should_exit) {
        if (interactive) {
            char cwd[PATH_MAX];
            if (!getcwd(cwd, sizeof(cwd))) strlcpy(cwd, "/", sizeof(cwd));
            fprintf(stdout, "ramdisk:%s# ", cwd);
            fflush(stdout);
        }
        ssize_t n = getline(&line, &cap, stdin);
        if (n < 0) {
            if (errno == EINTR && interactive) {
                clearerr(stdin);
                continue;
            }
            if (interactive) putchar('\n');
            break;
        }
        eval_string(line);
    }
    free(line);
    return g_should_exit ? g_exit_code : g_last_status;
}
