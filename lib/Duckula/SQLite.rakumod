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

#| 确保 `sqlite_scanner` 已加载。没装时默认 `INSTALL` + `LOAD`；
#| `:!install` 只试 `LOAD`，失败就报错（适合离线、扩展已缓存的场景）。
our sub ensure-sqlite($session, Bool:D :$install = True --> Nil) {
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
#| 同别名同路径幂等；路径不同直接报错。已有只读挂载时再要求可写也报错
#| （DuckDB 不允许同一别名换模式重挂），先 `detach-sqlite` 再挂。
#| 读默认 `READ_ONLY`；写（`to-sqlite` / `attach-sqlite(:!read-only)`）才放开。
our sub attach-sqlite(
    $session,
    Str:D $path,
    Str:D $alias = 'duckula_sqlite',
    Bool:D :$read-only = True,
    Bool:D :$install = True,
    --> Str
) is export {
    need-db-access($session, 'ATTACH');
    check-alias($alias);

    my Str $ident = quote-ident($alias);
    my $existing = Duckula::SqlDb::list-dbs($session).first(*<name> eq $alias);

    if $existing.defined {
        my Str $got  = $existing<path>;
        my Str $want = $path.IO.absolute.Str;
        my Str $abs  = $got.chars ?? $got.IO.absolute.Str !! '';
        unless $abs eq $want {
            die Duckula::X::Frame.new(
                reason => "sqlite alias '$alias' is already attached to "
                        ~ ($got.chars ?? $got !! '(in-memory)')
                        ~ '; detach it first or use another alias'
            );
        }
        # 读请求可以复用已有的可写挂载；写请求不能复用只读挂载。
        die Duckula::X::Frame.new(
            reason => "sqlite alias '$alias' is already attached read-only; "
                    ~ 'detach it first to write'
        ) if !$read-only && $existing<read-only>;
        return $ident;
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
our sub detach-sqlite($session, Str:D $alias --> Nil) is export {
    Duckula::SqlDb::detach-db($session, $alias);
}

#| 读 SQLite 表的 SQL。表名与别名都过 quote-ident。
our sub read-sqlite-table-sql(Str:D $table, Str:D :$alias! --> Str) is export {
    'SELECT * FROM ' ~ Duckula::SqlDb::qualified-table($table, :$alias);
}

#| 挂载后读一张表，返回 Frame。
our sub read-sqlite-table(
    $session,
    Str:D $table,
    Str:D :$db!,
    Str :$alias = 'duckula_sqlite',
    Bool:D :$read-only = True,
    Bool:D :$install = True
) is export {
    attach-sqlite($session, $db, $alias, :$read-only, :$install);
    $session.sql(read-sqlite-table-sql($table, :$alias));
}

#| 挂载后执行一段只读 SQL，返回 Frame。`:db` 不给时等价于 `$session.sql`。
our sub read-sqlite(
    $session,
    Str:D $sql,
    *@args,
    Str :$db,
    Str :$alias = 'duckula_sqlite',
    Bool:D :$read-only = True,
    Bool :$unsafe = False,
    Bool:D :$install = True
) is export {
    attach-sqlite($session, $db, $alias, :$read-only, :$install) if $db.defined;
    $session.sql($sql, |@args, :$unsafe);
}

#| 把一段查询结果写进 SQLite 表，`if_exists` 三态与 `SqlDb::write-sql-table`
#| 一致：fail / replace（默认）/ append。返回写进去的行数。
our sub write-sqlite-table(
    $session,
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
    my Bool $exists = Duckula::SqlDb::table-exists($session, $table, :$alias);

    if $mode eq 'append' {
        die Duckula::X::Frame.new(
            reason => "cannot append: table $target does not exist; "
                    ~ "use if_exists => 'replace' to create it"
        ) unless $exists;
        return $session.conn.execute("INSERT INTO $target $sql").Int;
    }

    if $mode eq 'fail' && $exists {
        die Duckula::X::Frame.new(
            reason => "table $target already exists; use if_exists => 'replace' "
                    ~ "or 'append'"
        );
    }

    my Str $verb = $mode eq 'replace'
        ?? 'CREATE OR REPLACE TABLE'
        !! 'CREATE TABLE';
    $session.conn.execute("$verb $target AS $sql");

    my $res = $session.conn.query('SELECT count(*) FROM ' ~ $target);
    $res.value.Int;
}
