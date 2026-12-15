use v6.d;
need Arrow::IPC::Read;
need Arrow::IPC::Format;
use Duckula::SQL;
use Duckula::X::Frame;
use Duckula::Frame;

#| Arrow IPC 读侧入口。
#|
#| 0.36 起有两条路：
#|
#| * **native**（默认）：交给 DuckDB 的 `nanoarrow` 扩展读 ——
#|   `CREATE TEMP TABLE ... AS SELECT * FROM read_arrow(?)`。字节在 C++ 里
#|   走，Raku 侧一个值都不碰；5 万行 × 3 列实测 2.75 s → 8 ms。嵌套列还
#|   原样落成 `STRUCT` / `MAP` / `T[]`，而不是文本。
#| * **raku**（兜底）：`Arrow::IPC::Read` 解码 + 逐值 Appender 灌入。没装
#|   扩展、或者设了 `DUCKULA_ARROW_RAKU=1` 时走这条，保持离线可用。
#|
#| 两条路都产出一张临时表，所以 `Frame` 的连接生命周期语义不变。
unit module Duckula::ArrowRead;

#| 环境开关：`DUCKULA_ARROW_RAKU=1` 强制走纯 Raku 解码（离线兜底 / 回归用）。
sub raku-engine-forced(--> Bool) is export {
    (%*ENV<DUCKULA_ARROW_RAKU> // '') eq '1';
}

our sub describe-ipc(Str:D $path --> Hash) is export {
    Arrow::IPC::Read::describe-ipc($path)
}

#| 这条连接能不能让 DuckDB 自己读 Arrow。
#|
#| `arrow-available` 会顺手 `LOAD` 扩展（不联网），所以先问它一次就等于
#| 把 native 路打通了；DB::DuckDB 太老、没有这个方法时按「不能用」处理。
my sub native-available($session --> Bool) {
    my $conn = $session.conn;
    return False unless $conn.defined && $conn.can('arrow-available');
    (try { $conn.arrow-available } // False) ?? True !! False;
}

#| 一个 Arrow 字段在 DuckDB 里应该是什么类型。
#|
#| 目标是**往返不丢**：`$df.to-arrow` 之后再读回来，列类型应当与原来一致
#| （`BIGINT` 还是 `BIGINT`，`DECIMAL(18,4)` 还是 `DECIMAL(18,4)`）。所以
#| 这里刻意不用「差不多就行」的宽类型。
my sub duck-type($f --> Str) {
    my %t = Arrow::IPC::Format::parse-format($f.format);

    given %t<kind> {
        when 'null'   { return 'VARCHAR' }
        when 'bool'   { return 'BOOLEAN' }
        when 'utf8'   { return 'VARCHAR' }
        when 'binary' { return 'BLOB' }
        when 'list'   { return duck-type($f.children[0]) ~ '[]' }
        when 'struct' {
            my @names = Arrow::IPC::Read::struct-names($f);
            my @kids = @($f.children);
            return 'STRUCT()' unless @kids.elems;
            return 'STRUCT(' ~ @kids.kv.map(-> $i, $c {
                quote-ident(@names[$i]) ~ ' ' ~ duck-type($c)
            }).join(', ') ~ ')';
        }
        when 'map' {
            my @kids = @($f.children);
            die "arrow-read: column '{$f.name}' is a Map without an entries field"
                unless @kids.elems && @(@kids[0].children).elems >= 2;
            return 'MAP(' ~ duck-type(@kids[0].children[0]) ~ ', '
                          ~ duck-type(@kids[0].children[1]) ~ ')';
        }

        default {
            given %t<tag> {
                when 2 {
                    my Str $base = %(8 => 'TINYINT', 16 => 'SMALLINT',
                                     32 => 'INTEGER', 64 => 'BIGINT'){%t<bitwidth>}
                        // die "arrow-read: unsupported Int bitWidth {%t<bitwidth>}";
                    return %t<signed> ?? $base !! 'U' ~ $base;
                }
                when 3 {
                    return %t<precision> == 2 ?? 'DOUBLE' !! 'REAL';
                }
                when 7 {
                    die "arrow-read: DECIMAL({%t<precision>},{%t<scale>}) exceeds "
                      ~ 'DuckDB\'s 38-digit limit'
                        if %t<precision> > 38;
                    return "DECIMAL({%t<precision>},{%t<scale>})";
                }
                when 8  { return 'DATE' }
                when 9  { return 'TIME' }
                when 10 {
                    return (%t<timezone> // '').chars ?? 'TIMESTAMPTZ' !! 'TIMESTAMP';
                }
                when 11 {
                    # Appender 的 cast 不支持 VARCHAR -> INTERVAL（DuckDB 只
                    # 实现了 SQL 侧的 cast），所以这里落成文本，用户要算就
                    # 自己 `::INTERVAL`。转成整数会丢语义：月不是固定天数。
                    return 'VARCHAR';
                }
                when 15 { return 'BLOB' }
                when 18 { return 'BIGINT' }
                default {
                    die "arrow-read: no DuckDB type for Arrow type '{$f.format}'";
                }
            }
        }
    }
}

#| 把一个字符串写成 DuckDB 容器字面量里的样子。
#|
#| 规矩不是 SQL 标准的「单引号双写」，而是 DuckDB 自己打印 VARCHAR 时的
#| 转义：反斜杠双写、单引号写成 `\'`。两种写法混用不会报错，只会**静默
#| 给出错误的字符串**（`'q''r'` 被读成 `qr`），所以必须与打印格式对齐，
#| 反过来的 cast 才认得回去。
sub quoted-str(Str $s --> Str) {
    "'" ~ $s.subst('\\', '\\\\', :g).subst("'", "\\'", :g) ~ "'";
}

#| 把一个值渲染成 DuckDB 的字面量文本，供 LIST / STRUCT / MAP 用。
#|
#| 三种容器各有各的写法，都是 DuckDB **能 cast 回来**的形式：
#|
#|     LIST    [1, 2, NULL]
#|     STRUCT  {'name': <value>, ...}
#|     MAP     {'key'=<value>, ...}
#|
#| 注意 MAP 不能用 `MAP {…}` 前缀，也不能用冒号 —— 那两种只在 SQL 字面量
#| 里成立，`VARCHAR -> MAP` 的 cast 只认 `{k=v}` 这种「打印出来的形式」。
sub render($v --> Str) {
    return 'NULL' unless $v.defined;
    given $v {
        when Arrow::IPC::Read::StructVal {
            '{' ~ $v.names.kv.map(-> $i, $n {
                quoted-str($n) ~ ': ' ~ render($v.vals[$i])
            }).join(', ') ~ '}';
        }
        when Arrow::IPC::Read::MapVal {
            '{' ~ $v.pairs.map({ quoted-str($_.key.Str) ~ '=' ~ render($_.value) }).join(', ') ~ '}';
        }
        when Array { '[' ~ $v.map({ render($_) }).join(', ') ~ ']' }
        when Str   { quoted-str($v) }
        when Bool  { $v ?? 'true' !! 'false' }
        # BLOB 走 DuckDB 的 `\xNN` 转义。这个转义得先经过容器字面量自身的
        # 一层反转义（`\x00` 在那一层会被吃成 `x00`），所以这里同样交给
        # `quoted-str` 把反斜杠双写 —— 与字符串是完全一样的规矩。
        when Blob  { quoted-str($v.map({ sprintf('\\x%02X', $_) }).join) }
        default    { $v.Str }
    }
}

#| 行内单元格：标量原样交给 Appender（走原生绑定，精度不丢），容器转成
#| 上面那种文本 —— Appender 没有 LIST / STRUCT / MAP 的专门接口。
sub cell($v --> Mu) {
    return Any unless $v.defined;
    given $v {
        when Array | Arrow::IPC::Read::StructVal | Arrow::IPC::Read::MapVal { return render($v) }
        default { return $v }
    }
}

#| 进程内的临时表编号。放在模块作用域而不是 `state`：`state` 在
#| `do { }` 块里每次进入都可能是新的闭包，编号会从 1 重来，第二次导入
#| 就覆盖了第一次的表。
my Int $arrow-seq = 0;

#| 指纹 -> 临时表名。
#|
#| 同一个文件重复读时复用同一个表名（`CREATE OR REPLACE` 重写同一张表），
#| 否则长会话里「读 N 次」就攒 N 张表。名字是进程级的：临时表本来就按
#| 连接隔离，另一个连接上的同名表互不影响。
my %INPUT-TABLE-NAMES;

sub input-table-name(Str:D $key --> Str) {
    %INPUT-TABLE-NAMES{$key} //= ('__duckula_arrow_' ~ (++$arrow-seq));
}

# ============================================================
# 解码缓存
# ============================================================

#| 指纹 → 解码产物。缓存项形如 `%(names => [...], types => [...], cols => [...])`。
#|
#| 只缓存**纯 Raku 值**：列名、DuckDB 类型串、逐列解码后的值。刻意不缓存
#| `Buf` / `Bytes` / `Tbl` —— 那些是字节窗口，持有底层 Buf，属于「解码过程」
#| 而非「解码结果」；留着它们等于把整个文件钉在内存里。也不缓存连接或表：
#| 那些是 session 私有的，见下面 `read-arrow` 的注释。
my %DECODE-CACHE;
my Lock $CACHE-LOCK .= new;
my Int $CACHE-HITS = 0;
my Int $CACHE-MISSES = 0;
my @CACHE-ORDER;                 # FIFO 淘汰顺序
my constant $CACHE-CAP = 8;      # 最多留几个文件的解码结果

#| 文件指纹：绝对路径 + 字节数 + mtime + ctime。
#|
#| 为什么不用内容哈希：那要先 slurp 整个文件，而 slurp 正是缓存想省掉的一部分
#| （虽然解码比 slurp 贵得多）。size + mtime 是标准的「文件变没变」判据，
#| 对「写完立刻再读」也够用 —— 写文件必然更新这两者之一。
#|
#| 但 `rsync -t` / `Copy-Item` 这类工具会**保留 mtime**：同大小同 mtime 的
#| 替换文件会命中旧缓存、读出旧内容（v0.52.0 修）。所以再把 ctime 也纳入
#| 指纹 —— 改写内容（哪怕恢复 mtime）会刷新 ctime。极端情形（内容变了、
#| size / mtime / ctime 三者全被恢复）仍可能误命中，这是不读内容的代价。
#|
#| 用绝对路径作键的一部分：相对路径从不同 cwd 指向同一个文件会被当成两个
#| 键（浪费但不错误），反过来同名不同路径串味才是真问题。
my sub file-fingerprint(Str:D $path --> Str) {
    my $io = $path.IO;
    $io.absolute ~ '\0' ~ $io.s ~ '\0' ~ $io.modified.Str ~ '\0' ~ $io.changed.Str;
}

#| 这个名字是否已经是连接里的表或视图（持久或临时）。
#|
#| `read-arrow(:name)` 以前直接 `CREATE OR REPLACE TEMP TABLE`，会把同名持久表
#| 静默遮住（`select * from main.t` 也读到导入数据），第二次同名读还会把
#| 第一次读到的 Frame 内容换掉。现在先查目录，撞名直接报错。
my sub object-exists($conn, Str:D $name --> Bool) {
    my $res = $conn.query(
        'SELECT (SELECT count(*) FROM duckdb_tables() WHERE table_name = ?)'
        ~ ' + (SELECT count(*) FROM duckdb_views() WHERE view_name = ?) AS n',
        $name, $name,
    );
    $res.arrays.List[0][0].Int > 0;
}

#| 查缓存，未命中记一次 miss。命中返回 Hash，否则返回 Nil。
my sub cache-get(Str:D $key) {
    my $hit;
    $CACHE-LOCK.protect: {
        if %DECODE-CACHE{$key}:exists {
            $CACHE-HITS++;
            $hit = %DECODE-CACHE{$key};
        }
        else {
            $CACHE-MISSES++;
        }
    }
    $hit;
}

#| 存缓存。超过上限按 FIFO 淘汰最老的条目 —— 解码结果是全部行数据，
#| 不加约束的话长期运行的进程会一直攒着，这不是"优化"而是内存泄漏。
my sub cache-put(Str:D $key, $entry --> Nil) {
    $CACHE-LOCK.protect: {
        unless %DECODE-CACHE{$key}:exists {
            @CACHE-ORDER.push($key);
            if @CACHE-ORDER.elems > $CACHE-CAP {
                my Str $oldest = @CACHE-ORDER.shift;
                %DECODE-CACHE{$oldest}:delete;
            }
        }
        %DECODE-CACHE{$key} = $entry;
    }
}

#| 运行时观测缓存效果（命中/未命中/当前条目数）。
our sub arrow-cache-stats(--> Hash) is export {
    $CACHE-LOCK.protect: {
        %( hits => $CACHE-HITS, misses => $CACHE-MISSES,
           entries => %DECODE-CACHE.elems );
    }
}

#| 清空解码缓存（拿到新计数器的干净起点，测试与手动释放内存都用）。
our sub clear-arrow-cache(--> Nil) is export {
    $CACHE-LOCK.protect: {
        %DECODE-CACHE = ();
        @CACHE-ORDER = ();
        $CACHE-HITS = 0;
        $CACHE-MISSES = 0;
    }
}



#| 纯解码：IPC 字节 -> 可缓存的列值。解码本身在 Arrow::IPC 包里，
#| 这里只把 Arrow format 串映射成 DuckDB 类型（类型映射属于本项目的职责）。
my sub decode-arrow(Str:D $path --> Hash) {
    my %raw = Arrow::IPC::Read::decode-ipc($path);
    my @types = %raw<fields>.List.map({ duck-type($_) });
    %( names => %raw<names>, types => @types.List, cols => %raw<cols> );
}

#| 把 Arrow 文件读成 Frame（一张临时表）。
#|
#| 默认交给 DuckDB 读；`DUCKULA_ARROW_RAKU=1` 或扩展不可用时退回纯 Raku
#| 解码。两条路给出的 Frame 语义一致：都指向本连接里的一张临时表。
#|
#| `:native(False)` 是单次调用级别的同一开关，调试用。
our sub read-arrow(Mu $session, Str:D $path, Str :$name,
                   Bool :$native = True --> Duckula::Frame) is export {
    die Duckula::X::Frame.new(reason => "read-arrow: no such file '$path'")
        unless $path.IO.f;

    # 引擎也进表名：native 与纯 Raku 的类型映射不完全一样（例如 INTERVAL
    # 在 native 侧是原生类型、兜底侧落成 VARCHAR），两次读不该共用一张表，
    # 否则「native 与兜底逐行对比」之类的检查会拿同一张表和自己比。
    my Bool $try-native = $native && !raku-engine-forced() && native-available($session);
    my Str $engine = $try-native ?? 'native' !! 'raku';
    my Str $table = $name // input-table-name(
        'arrow:' ~ $engine ~ ':' ~ file-fingerprint($path)
    );

    # `CREATE OR REPLACE` 只该替换**我们自己**按指纹生成的临时表；显式
    # `:name` 撞上已有表/视图时必须报错，否则会静默遮住持久表、或让前一次
    # 读到的 Frame 悄悄换成新文件的内容。
    if $name.defined && object-exists($session.conn, $name) {
        die Duckula::X::Frame.new(
            reason => "read-arrow: object '$name' already exists in this connection; "
                    ~ "choose a different :name (read-arrow no longer silently replaces it)"
        );
    }

    # ---- native：DuckDB 自己读 ----
    # 一条 CTAS 就完事，Raku 侧不碰任何单元格；类型也由 DuckDB 从 Arrow
    # schema 直接落成（嵌套列是真正的 STRUCT / MAP / T[]，不是文本）。
    #
    # 失败就退回纯 Raku，而不是直接抛：nanoarrow 对「零 record batch 的
    # 合法空文件」会报 `Expected continuation token (0xFFFFFFFF) but got
    # 16`（pyarrow 认为文件没问题），这类输入本来就该按空表读出来。
    if $try-native {
        my Str $sql = 'CREATE OR REPLACE TEMP TABLE ' ~ quote-ident($table)
                    ~ ' AS SELECT * FROM read_arrow(?)';
        my Bool $ok = False;
        {
            CATCH { default { } }
            $session.conn.execute($sql, $path);
            $ok = True;
        }

        if $ok {
            return Duckula::Frame.new(
                session      => $session,
                relation-sql => 'SELECT * FROM ' ~ quote-ident($table),
            );
        }
    }

    # ---- 兜底：纯 Raku 解码 ----
    # 缓存的是纯解码产物（列名 / 类型 / 列值），不含 Buf、连接或临时表。
    my Str $key = file-fingerprint($path);
    my $decoded = cache-get($key);
    unless $decoded.defined {
        $decoded = decode-arrow($path);
        cache-put($key, $decoded);
    }

    my @names = $decoded<names>.List;
    my @types = $decoded<types>.List;
    my @cols  = $decoded<cols>.List;

    my Str $cols-sql = @names.kv.map(-> $i, $n {
        quote-ident($n) ~ ' ' ~ @types[$i]
    }).join(', ');

    $session.conn.execute(
        'CREATE OR REPLACE TEMP TABLE ' ~ quote-ident($table) ~ " ($cols-sql)"
    );

    my Int $rows = @cols.elems ?? @cols[0].elems !! 0;
    if $rows {
        # 一次 Appender 灌完。分 chunk 在这里没意义 —— @cols 已经全部常驻内存
        # （来自解码缓存），chunk 反而引入多事务 + 多次 handle 开/关的开销。
        # conn.appender 打开一次 native handle，Appender 自带事务，free 时
        # flush + commit，整批原子。
        my $ap = $session.conn.appender($table);
        LEAVE try { $ap.free };
        my @all-rows = (^$rows).map: -> int $r {
            [ (^@names.elems).map({ cell(@cols[$_][$r]) }) ]
        };
        $ap.append-rows(@all-rows);
    }

    Duckula::Frame.new(
        session      => $session,
        relation-sql => 'SELECT * FROM ' ~ quote-ident($table),
    );
}
