use v6.d;
use Duckula::SQL;
use Duckula::SqlDb;
use Duckula::X::Frame;

#| SQLite 读写（v1.1.0）：把 DuckDB 的 `sqlite_scanner` 扩展包成 Duckula 入口。
#|
#| 和 `Duckula::SqlDb` 的区别只有一条：那个走不带 TYPE 的 `ATTACH`，只认
#| DuckDB 自己的库文件；SQLite 必须显式写 `(TYPE SQLITE)`，还要先 `LOAD`
#| 扩展。这里把这些步骤收进来，读写都走同一套 `sql-literal` / `quote-ident`
#| 转义，注入模型与 `Duckula::SqlDb` 一致。
#|
#| 扩展首次使用需要 `INSTALL sqlite`（联网下载，之后落在
#| `~/.duckdb/extensions` 缓存）；`ensure-sqlite(:!install)` 可以在离线环境
#| 只尝试 `LOAD`，装不上就明确报错。
unit module Duckula::SQLite;

my sub need-db-access($session, Str:D $what --> Nil) {
    die Duckula::X::Frame.new(
        reason => "$what needs file-system access, but this session is sandboxed; "
                ~ 'create it with Duckula::Session.new(:!sandbox) to allow it'
    ) if $session.sandboxed;
}

my sub check-alias(Str:D $alias --> Nil) {
    die Duckula::X::Frame.new(reason => 'sqlite alias must not be empty')
        unless $alias.chars;
}

#| 规范化的路径身份：优先 resolve（消掉 symlink / ..），否则用 absolute；
#| Windows 大小写不敏感，统一小写与反斜杠。
my sub canonical-path(Str:D $path --> Str) {
    my Str $abs = $path.IO.absolute.Str;
    if $path.IO.e {
        my $resolved = try { $path.IO.resolve.Str };
        $abs = $resolved if $resolved.defined;
    }
    if $*DISTRO.is-win {
        $abs = $abs.subst('/', '\\', :g).lc;
    }
    $abs;
}

#| 查一个别名当前挂在哪、是否只读。不存在时返回空 Hash。
#| 不用 list-dbs：它用 '|' 和换行拼接字段，路径里含这些字符会解析错位。
my sub attachment-info($session, Str:D $alias --> Hash) {
    my $rows = $session.conn.query(
        "SELECT coalesce(string_agg(coalesce(path, ''), ''), '') AS p, "
        ~ "coalesce(string_agg(CASE WHEN readonly THEN '1' ELSE '0' END, ''), '') AS ro "
        ~ 'FROM duckdb_databases() WHERE database_name = ?',
        $alias
    ).arrays;
    my @row = $rows[0].List;
    return %() unless @row[1].defined && @row[1].Str.chars;
    %(path => @row[0].Str, read-only => @row[1].Str eq '1');
}

#| 所有已挂载的库：name => path。用于发现同一文件换别名重复挂载。
my sub attachments($session --> List) {
    $session.conn.query(
        "SELECT database_name, coalesce(path, '') AS p FROM duckdb_databases()"
    ).arrays.map(-> $row {
        %(name => $row[0].Str, path => $row[1].Str)
    }).List;
}

#| 确保 `sqlite_scanner` 已加载。没装时默认 `INSTALL` + `LOAD`；
#| `:!install` 只试 `LOAD`，失败就报错（适合离线、扩展已缓存的场景）。
our sub ensure-sqlite(Mu $session, Bool:D :$install = True --> Nil) {
    my $loaded = $session.conn.query(
        "SELECT count(*) FROM duckdb_extensions() "
        ~ "WHERE extension_name = 'sqlite_scanner' AND loaded"
    ).value;
    return if $loaded.defined && $loaded.Int;

    need-db-access($session, 'LOAD sqlite');
    my $ok = try { $session.conn.execute('LOAD sqlite'); True };
    return if $ok;

    die Duckula::X::Frame.new(
        reason => 'sqlite extension is not installed; run INSTALL sqlite once '
                ~ '(it needs network access), or create the session without :sandbox'
    ) unless $install;

    $session.conn.execute('INSTALL sqlite');
    $session.conn.execute('LOAD sqlite');
}

#| 挂一个 SQLite 文件，返回已 quote 的别名。
#|
#| 同别名同路径幂等；路径不同直接报错。同一别名下从只读切到可写时，
#| 自动 `DETACH` 后按可写重挂（relation-sql 仍引用同一别名，Frame 不受影响）。
#| 同一文件换别名会被拒绝，避免 SQLite 层开第二个句柄。
#| 读默认 `READ_ONLY`；写（`to-sqlite` / `attach-sqlite(:!read-only)`）才放开。
our sub attach-sqlite(
    Mu $session,
    Str:D $path,
    Str:D $alias = 'duckula_sqlite',
    Bool:D :$read-only = True,
    Bool:D :$install = True,
    --> Str
) is export {
    need-db-access($session, 'ATTACH');
    check-alias($alias);

    my Str $ident = quote-ident($alias);
    my Str $want  = canonical-path($path);
    my $existing  = attachment-info($session, $alias);

    if $existing {
        my Str $got = $existing<path>;
        my Str $abs = $got.chars ?? canonical-path($got) !! '';
        unless $abs eq $want {
            die Duckula::X::Frame.new(
                reason => "sqlite alias '$alias' is already attached to "
                        ~ ($got.chars ?? $got !! '(in-memory)')
                        ~ '; detach it first or use another alias'
            );
        }
        if !$read-only && $existing<read-only> {
            # 同一别名、同一路径，读→写：先拆后挂，自动切成可写。
            Duckula::SqlDb::detach-db($session, $alias);
        } else {
            return $ident;
        }
    }

    # 同一文件不允许换别名重复挂载：SQLite 层会开第二个句柄。
    my $dup = attachments($session).first(-> $db {
        $db<name> ne $alias && $db<path>.chars
            && canonical-path($db<path>) eq $want
    });
    if $dup.defined {
        die Duckula::X::Frame.new(
            reason => "sqlite file '$path' is already attached as alias "
                    ~ "'$dup<name>'; reuse that alias or detach it first"
        );
    }

    die Duckula::X::Frame.new(reason => "no such file '$path'")
        if $read-only && !$path.IO.f;

    ensure-sqlite($session, :$install);

    my Str $opts = $read-only ?? ' (TYPE SQLITE, READ_ONLY)' !! ' (TYPE SQLITE)';
    $session.conn.execute(
        'ATTACH ' ~ sql-literal($path) ~ ' AS ' ~ $ident ~ $opts
    );
    $ident;
}

#| 拆掉一个 SQLite 挂载。别名走 quote-ident，和 `detach-db` 同一条路径。
our sub detach-sqlite(Mu $session, Str:D $alias --> Nil) is export {
    Duckula::SqlDb::detach-db($session, $alias);
}

#| 读 SQLite 表的 SQL。表名与别名都过 quote-ident。
our sub read-sqlite-table-sql(Str:D $table, Str:D :$alias! --> Str) is export {
    'SELECT * FROM ' ~ Duckula::SqlDb::qualified-table($table, :$alias);
}

#| 挂载后读一张表，返回 Frame。
our sub read-sqlite-table(
    Mu $session,
    Str:D $table,
    Str:D :$db!,
    Str :$alias = 'duckula_sqlite',
    Bool:D :$read-only = True,
    Bool:D :$install = True
    --> Any
) is export {
    attach-sqlite($session, $db, $alias, :$read-only, :$install);
    $session.sql(read-sqlite-table-sql($table, :$alias));
}

#| 挂载后执行一段只读 SQL，返回 Frame。`:db` 不给时等价于 `$session.sql`。
our sub read-sqlite(
    Mu $session,
    Str:D $sql,
    *@args where { @args.all ~~ Any },
    Str :$db,
    Str :$alias = 'duckula_sqlite',
    Bool:D :$read-only = True,
    Bool :$unsafe = False,
    Bool:D :$install = True
    --> Any
) is export {
    attach-sqlite($session, $db, $alias, :$read-only, :$install) if $db.defined;
    $session.sql($sql, |@args, :$unsafe);
}

#| SQLite 标识符大小写不敏感：存在性判断必须按 lower(name) 比较。
my sub sqlite-table-exists($session, Str:D $table, Str:D $alias --> Bool) {
    my $r = $session.conn.query(
        "SELECT count(*) FROM information_schema.tables "
        ~ 'WHERE table_catalog = ? AND lower(table_name) = lower(?)',
        $alias, $table
    );
    so $r.value.Int;
}

#| SQLite 存不了 LIST/STRUCT/MAP/UNION/ARRAY，扩展会静默写成 VARCHAR。
#| 在写入前拦下来，要求调用方显式转成 JSON/VARCHAR。
my sub reject-unsupported-types($session, Str:D $sql --> Nil) {
    my Str $probe = $sql.trim.subst(/ ';' \s* $ /, '');
    my $rows = $session.conn.query('DESCRIBE ' ~ $probe).arrays;
    for $rows.list -> $row {
        my Str $name = $row[0].Str;
        my Str $type = $row[1].Str;
        if $type ~~ /:i ^(STRUCT|MAP|UNION|LIST|ARRAY)<|w>/
            || $type ~~ /\[/
            || $type ~~ /:i <|w>(STRUCT|MAP|UNION|LIST|ARRAY)\s*\(/ {
            die Duckula::X::Frame.new(
                reason => "cannot write column '$name' of type '$type' to SQLite: "
                        ~ 'SQLite has no lossless representation; '
                        ~ 'cast it to JSON/VARCHAR first'
            );
        }
    }
}

#| 把一段查询结果写进 SQLite 表，`if_exists` 三态与 `SqlDb::write-sql-table`
#| 一致：fail / replace（默认）/ append。返回写进去的行数。
#|
#| 表存在性按 SQLite 的大小写不敏感规则判断。LIST/STRUCT/MAP/UNION/ARRAY
#| 这类 SQLite 没有的嵌套类型会在写入前直接拒绝；DECIMAL 等标量类型按
#| SQLite 动态类型落成 TEXT/VARCHAR，属于已知的类型映射。
our sub write-sqlite-table(
    Mu $session,
    Str:D $sql,
    Str:D $table,
    Str:D :$alias!,
    Str:D :$if-exists = 'replace',
    --> Int
) is export {
    my Str $mode = $if-exists.lc;
    die Duckula::X::Frame.new(
        reason => "unknown if_exists '$if-exists'; use 'fail', 'replace' or 'append'"
    ) unless $mode eq 'fail' | 'replace' | 'append';

    my Str $target = Duckula::SqlDb::qualified-table($table, :$alias);
    my Bool $exists = sqlite-table-exists($session, $table, $alias);

    if $mode eq 'append' {
        die Duckula::X::Frame.new(
            reason => "cannot append: table $target does not exist; "
                    ~ "use if_exists => 'replace' to create it"
        ) unless $exists;
        reject-unsupported-types($session, $sql);
        return $session.conn.execute("INSERT INTO $target $sql").Int;
    }

    if $mode eq 'fail' && $exists {
        die Duckula::X::Frame.new(
            reason => "table $target already exists; use if_exists => 'replace' "
                    ~ "or 'append'"
        );
    }

    reject-unsupported-types($session, $sql);

    my Str $verb = $mode eq 'replace'
        ?? 'CREATE OR REPLACE TABLE'
        !! 'CREATE TABLE';
    $session.conn.execute("$verb $target AS $sql");

    my $res = $session.conn.query('SELECT count(*) FROM ' ~ $target);
    $res.value.Int;
}
