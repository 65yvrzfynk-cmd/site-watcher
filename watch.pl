#!/usr/bin/perl
# 사이트 새 글 감시 스크립트 (1시간마다 launchd가 실행)
# 새 글이 있으면: macOS 알림 + 새소식.html 페이지를 열어 링크/포스터 표시
use strict; use warnings; use utf8;
use JSON::PP; use File::Path qw(make_path); use POSIX qw(strftime);
binmode STDOUT, ':utf8'; binmode STDERR, ':utf8';

my $DIR   = $ENV{SW_DIR} || "$ENV{HOME}/Library/Application Support/SiteWatcher";
my $NTFY  = $ENV{SW_NTFY} || "";            # 폰 알림 채널 (ntfy)
my $MAC   = ($^O eq "darwin" && !$ENV{CI});  # 맥에서 실행 중이면 맥 알림/페이지도 사용
my $STATE = "$DIR/state.json";
my $POST  = "$DIR/posters";
my $PAGE  = "$DIR/새소식.html";
make_path($POST);
my $UA = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120 Safari/537.36';

# 고흥군 게시판 중 '청년 복지 정책'으로 볼 키워드 (필요하면 추가/삭제)
my $WELFARE = qr/복지|지원|정책|수당|카드|연금|보험료|주거|월세|전세|임대|장학|바우처|일자리|취업|창업|대출|이자|청년도전|모집/;
# 모어덴에서 찾을 제목 (대소문자 구분 없음)
my $MOREDEN = qr{doctor'?s?\s*'?s?\s*endo|닥터스\s*엔도|jpda}i;

sub get {
    my ($url, $post, $cookie) = @_;
    my @cmd = ('curl', '-sL', '--max-time', '40', '-A', $UA);
    push @cmd, ('-b', $cookie) if $cookie;
    push @cmd, ('-X', 'POST', '--data', $post) if defined $post;
    open(my $fh, '-|', @cmd, $url) or return '';
    local $/; my $s = <$fh>; close $fh;
    utf8::decode($s) if defined $s;
    return $s // '';
}
sub clean { my $t = shift // ''; $t =~ s/<[^>]+>//g; $t =~ s/&#0?39;/'/g; $t =~ s/&quot;/"/g; $t =~ s/&amp;/&/g; $t =~ s/\s+/ /g; $t =~ s/^ | $//g; $t }

# ---- 사이트별 목록 가져오기: [{id,title,url,images?}] ----
my %sites = (
  goheung => { name => '고흥군 청년센터', fetch => sub {
    my $s = get('https://goheung.go.kr/youth/boardList.do?boardId=YOUTH000001&pageId=youth30');
    my @r;
    while ($s =~ /data-seq="(\d+)">(.*?)<\/a>/sg) {
      my ($id, $t) = ($1, clean($2));
      push @r, { id => $id, title => $t, match => ($t =~ $WELFARE ? 1 : 0),
        url => "https://goheung.go.kr/youth/boardView.do?pageId=youth30&boardId=YOUTH000001&seq=$id" };
    }
    \@r } },
  moreden => { name => "모어덴 세미나", fetch => sub {
    my $s = get('https://public-api.moreden.co.kr/community/management/seminar/list');
    my $j = eval { JSON::PP->new->utf8(0)->decode($s) } or return undef;
    my @r;
    for my $e (@{$j->{board} || []}, @{$j->{recommend} || []}) {
      push @r, { id => $e->{bid}, title => $e->{title}, match => ($e->{title} =~ $MOREDEN ? 1 : 0),
        url => "https://moreden.co.kr/management/seminar/$e->{bid}",
        images => [ $e->{thumbnail} ? $e->{thumbnail} : () ] };
    }
    \@r } },
  shinwon => { name => '신원샵 공지(세미나)', poster => 1, fetch => sub {
    my $s = get('https://shinwonshop.co.kr/board/list.php?bdId=notice');
    my @r;
    while ($s =~ /<tr data-sno="(\d+)".*?<strong>(.*?)<\/strong>/sg) {
      push @r, { id => $1, title => clean($2), match => 1,
        url => "https://shinwonshop.co.kr/board/view.php?bdId=notice&sno=$1" };
    }
    \@r } },
  dentalbean => { name => '덴탈빈 오프라인 세미나', fetch => sub {
    my $s = get('https://www.dentalbean.com/Seminar/OfflineList.aspx',
      '_method=Lf_SearchList&_searchText=&_lMenuKey=1050&_cateKey=1074&_pageSize=30&_currentPage=1',
      'CountryCd=KR; foreignYn=N');   # 해외(GitHub 서버)에서 접속해도 국내 목록을 받도록
    my $j = eval { JSON::PP->new->utf8(0)->decode($s) } or return undef;
    my @r;
    for my $e (@{$j->{dataTable} || []}) {
      push @r, { id => $e->{PrKey}, title => clean($e->{PrNm}), match => 1,
        url => "https://www.dentalbean.com/Seminar/OfflineDetail.aspx?_cateKey=1074&_prKey=$e->{PrKey}",
        images => [ $e->{ImgUrl} ? "https://img.dentalbean.com$e->{ImgUrl}" : () ] };
    }
    \@r } },
);

# 신원샵 글 본문의 포스터 이미지 받기
sub shinwon_posters {
    my $it = shift;
    my $s = get($it->{url});
    my (%seen, @imgs);
    while ($s =~ /<img[^>]+src="([^"]+\/editor\/board\/notice\/$it->{id}\/[^"]+)"/g) { push @imgs, $1 unless $seen{$1}++ }
    $it->{images} = [@imgs];
    return [] unless $MAC;   # GitHub에서는 이미지 주소만 폰으로 보냄
    my @files; my $n = 0;
    for my $u (@imgs) {
        my ($ext) = $u =~ /(\.\w+)$/; $ext //= '.jpg';
        my $f = "$POST/shinwon_$it->{id}_" . (++$n) . $ext;
        system('curl', '-s', '--max-time', '60', '-A', $UA, '-o', $f, $u) == 0 and push @files, $f;
    }
    return \@files;
}

my $state = -e $STATE ? do { local $/; open my $f, '<:raw', $STATE; decode_json(<$f>) } : {};
my (@new, @errors);
for my $key (sort keys %sites) {
    my $site = $sites{$key};
    my $list = eval { $site->{fetch}->() };
    if (!$list || !@$list) { push @errors, $site->{name}; next }   # 사이트 구조 변경/접속 실패
    my $first = !exists $state->{$key};
    my %seen = map { $_ => 1 } @{$state->{$key} || []};
    for my $it (@$list) {
        next if $seen{$it->{id}}++;
        push @{$state->{$key}}, "$it->{id}";
        next if $first || !$it->{match};
        $it->{site} = $site->{name};
        $it->{files} = shinwon_posters($it) if $site->{poster};
        push @new, $it;
    }
    # 최근 500개만 기억
    my @k = @{$state->{$key} || []}; splice(@k, 0, @k - 500) if @k > 500; $state->{$key} = \@k;
}
open my $sf, '>:raw', "$STATE.tmp"; print $sf encode_json($state); close $sf; rename "$STATE.tmp", $STATE;

my $now = strftime('%Y-%m-%d %H:%M', localtime);
open my $lg, '>>:utf8', "$DIR/log.txt";
print $lg "$now 새 글 " . scalar(@new) . "개" . (@errors ? " / 확인 실패: @errors" : '') . "\n";
print $lg "   - [$_->{site}] $_->{title} $_->{url}\n" for @new;
close $lg;
print "$now 새 글 " . scalar(@new) . "개" . (@errors ? " / 확인 실패: @errors" : '') . "\n";
print "  [$_->{site}] $_->{title}\n" for @new;

# 폰 알림 (ntfy). click: 눌렀을 때 열 주소, attach: 이미지 주소
sub push_phone {
    my ($title, $msg, $click, $attach) = @_;
    return unless $NTFY;
    my $body = JSON::PP->new->utf8->encode({ topic => $NTFY, title => $title, message => $msg,
        ($click ? (click => $click) : ()), ($attach ? (attach => $attach) : ()) });
    system('curl', '-s', '-o', '/dev/null', '--max-time', '30', '-H', 'Content-Type: application/json', '-d', $body, 'https://ntfy.sh/');
}
sub mac_notify { return unless $MAC; my ($title, $msg) = @_; s/["\\]/ /g for $title, $msg;
    system('osascript', '-e', qq{display notification "$msg" with title "$title" sound name "Glass"}) }
sub notify { push_phone(@_[0,1]); mac_notify(@_) }

# 폰: 새 글마다 한 개씩 (포스터가 여러 장이면 장마다)
for my $it (@new) {
    my @img = @{$it->{images} || []};
    push_phone("[$it->{site}]", $it->{title}, $it->{url}, $img[0]);
    push_phone("[$it->{site}] 포스터 $_/" . scalar(@img), $it->{title}, $it->{url}, $img[$_-1]) for 2 .. @img;
}
sub esc { my $t = shift // ''; $t =~ s/&/&amp;/g; $t =~ s/</&lt;/g; $t =~ s/>/&gt;/g; $t =~ s/"/&quot;/g; $t }

if (@new && $MAC) {
    # 새소식 페이지 맨 위에 추가
    my $old = -e $PAGE ? do { local $/; open my $f, '<:utf8', $PAGE; <$f> } : '';
    $old =~ s/.*<!--ITEMS-->//s; $old =~ s/<\/body>.*//s;
    my $block = "<section><h2>$now</h2>";
    for my $it (@new) {
        $block .= '<div class="item"><span class="site">' . esc($it->{site}) . '</span> <a href="' . esc($it->{url}) . '">' . esc($it->{title}) . '</a>';
        my @pics = map { 'file://' . $_ } @{$it->{files} || []};
        @pics = @{$it->{images} || []} unless @pics;
        $block .= '<div><img src="' . esc($_) . '"></div>' for @pics;
        $block .= '</div>';
    }
    $block .= '</section>';
    open my $pf, '>:utf8', $PAGE;
    print $pf qq{<!DOCTYPE html><html lang="ko"><head><meta charset="utf-8"><title>새소식</title><style>
body{font-family:-apple-system,sans-serif;max-width:900px;margin:30px auto;padding:0 16px;color:#222}
h2{font-size:15px;color:#888;border-bottom:1px solid #ddd;padding-bottom:4px;margin-top:32px}
.item{margin:14px 0}.site{font-size:12px;background:#eef;padding:2px 6px;border-radius:4px}
a{font-size:16px;color:#1a5fd0}img{max-width:100%;margin-top:8px;border:1px solid #eee}</style></head><body>
<h1>사이트 새소식</h1><!--ITEMS-->$block$old</body></html>};
    close $pf;
    my $msg = join(' / ', map { "[$_->{site}] $_->{title}" } @new);
    mac_notify('새 글 ' . scalar(@new) . '개', substr($msg, 0, 200));
    system('open', $PAGE);
}

# 같은 사이트가 연속으로 실패하면 알림 (구조가 바뀌었을 가능성)
my $fails = $state->{_fails} || {};
for my $key (keys %sites) {
    my $failed = grep { $_ eq $sites{$key}{name} } @errors;
    $fails->{$key} = $failed ? ($fails->{$key} || 0) + 1 : 0;
    notify('사이트 확인 실패', "$sites{$key}{name}: 10번 연속(약 2시간) 읽지 못하고 있어요") if $fails->{$key} == 10;
}
$state->{_fails} = $fails;
open $sf, '>:raw', "$STATE.tmp"; print $sf encode_json($state); close $sf; rename "$STATE.tmp", $STATE;
