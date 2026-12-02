# Checks a flake.lock against the refs its inputs follow. Prevents fetching a forks commit through the parent repos url
# The refs have to be the ones flake.nix declares, for nested inputs as well. Needs nix to evaluate it.
# With --min-age, a rev also has to be at least that old.

const INPUTS_NIX = path self inputs.nix

const CHANNEL = '^https://channels\.nixos\.org/(?<channel>(nixos|nixpkgs)-[a-z0-9.\-]+)/nixexprs\.tar\.(xz|zst)$'
const RELEASE = '^https://releases\.nixos\.org/(nixos|nixpkgs)/[a-z0-9.\-]+/[a-z]+-[0-9a-z.\-]+\.(?<short>[0-9a-f]{12})/nixexprs\.tar\.(xz|zst)$'

# Whether rev is on ref in repo and old enough. ref null means the default branch
def check-rev [name: string, repo: string, ref: any, rev: string, min_age: duration]: nothing -> record {
    let ref = $ref | default (gh api $"repos/($repo)" --jq .default_branch)
    let compare = gh api $"repos/($repo)/compare/($rev)...($ref)?per_page=1" --jq .status | complete
    if $compare.exit_code != 0 {
        return {input: $name, ok: false, detail: $"($rev) is unknown to ($repo)"}
    }
    # base...head is "ahead" when the ref contains the rev and moved past it
    let status = $compare.stdout | str trim
    if $status not-in [ahead identical] {
        return {input: $name, ok: false, detail: $"($rev) is not on ($repo) ($ref) \(($status)\)"}
    }

    let date = gh api $"repos/($repo)/commits/($rev)" --jq .commit.committer.date | into datetime
    let age = (date now) - $date
    if $age < $min_age {
        return {input: $name, ok: false, detail: $"($rev) is only ($age | format duration hr) old, needs ($min_age)"}
    }
    {input: $name, ok: true, detail: $"($rev | str substring 0..11) on ($repo) ($ref), ($age | format duration day) old"}
}

def check-github [name: string, original: record, locked: record, min_age: duration]: nothing -> record {
    let declared = $"($original.owner)/($original.repo)" | str lowercase
    let actual = $"($locked.owner)/($locked.repo)" | str lowercase
    if $declared != $actual {
        return {input: $name, ok: false, detail: $"locked ($actual) but follows ($declared)"}
    }
    if ($original.rev? | is-not-empty) and $original.rev != $locked.rev {
        return {input: $name, ok: false, detail: $"pinned to ($original.rev) but locked ($locked.rev)"}
    }
    check-rev $name $declared ($original.rev? | default $original.ref?) $locked.rev $min_age
}

def check-channel [name: string, original: record, locked: record, min_age: duration]: nothing -> record {
    let channel = $original.url | parse --regex $CHANNEL
    let release = $locked.url | parse --regex $RELEASE
    if ($channel | is-empty) or ($release | is-empty) {
        return {input: $name, ok: false, detail: $"tarball ($locked.url) is not a NixOS channel release"}
    }
    if not ($locked.rev starts-with $release.0.short) {
        return {input: $name, ok: false, detail: $"($locked.url) does not belong to rev ($locked.rev)"}
    }
    # every channel has a nixpkgs branch of the same name that it is built from
    check-rev $name nixos/nixpkgs $channel.0.channel $locked.rev $min_age
}

# Isolate untrusted flake.nix eval
def declared-inputs [content: string]: nothing -> record {
    let dir = mktemp --directory
    $content | save --raw ($dir | path join flake.nix)
    cp $INPUTS_NIX ($dir | path join inputs.nix)
    let args = [
        --extra-experimental-features "nix-command flakes"
        eval --impure --json
        --option restrict-eval true
        --option allow-import-from-derivation false
        -I $dir
        --expr $"import ($dir)/inputs.nix ($dir)/flake.nix"
    ]
    let result = do {
        hide-env --ignore-errors GH_TOKEN GITHUB_TOKEN
        ^timeout 60 nix ...$args | complete
    }
    rm --recursive $dir
    if $result.exit_code != 0 {
        error make {msg: $"can't evaluate flake.nix: ($result.stderr)"}
    }
    $result.stdout | from json
}

# flake.nix of a locked input, null if it isn't a flake
def upstream-flake [node: record]: nothing -> any {
    if $node.flake? == false {
        return null
    }
    # check-channel made sure that the rev of a tarball is from nixpkgs
    let repo = if $node.locked.type == github { $"($node.locked.owner)/($node.locked.repo)" } else { "nixos/nixpkgs" }
    let file = [$node.locked.dir? flake.nix] | compact --empty | str join /
    gh api $"repos/($repo)/contents/($file)?ref=($node.locked.rev)" -H "Accept: application/vnd.github.raw"
}

# follows is relative to the flake that declares it, the lock has it relative to root
def absolute-follows [input: record, base: list<string>]: nothing -> record {
    if $input.follows == null {
        return $input
    }
    let target = $input.follows | split row / | where $it != ""
    $input | update follows (if ($target | is-empty) { [] } else { $base ++ $target })
}

# Flattens inputs.<name>.inputs into list {path, input}
def collect-overrides [inputs: record, path: list<string>, base: list<string>]: nothing -> list<any> {
    $inputs | transpose name input | each {|it|
        let at = $path ++ [$it.name]
        let own = if $it.input.ref != null or $it.input.follows != null {
            [{path: $at, input: (absolute-follows $it.input $base)}]
        } else {
            []
        }
        $own ++ (collect-overrides $it.input.inputs $at $base)
    } | flatten
}

def same-record [a: record, b: record]: nothing -> bool {
    ($a | transpose k v | sort-by k) == ($b | transpose k v | sort-by k)
}

def check-inputs [lock: record, key: string, path: list<string>, declared: record, overrides: list<any>, bad: list<string>]: nothing -> list<any> {
    let locked = $lock.nodes | get $key | get --optional inputs | default {}

    ($declared | columns) ++ ($locked | columns) | uniq | each {|name|
        let at = $path ++ [$name]
        let label = $at | str join /
        let own = $declared | get --optional $name
        let edge = $locked | get --optional $name
        if $own == null {
            return [{input: $label, ok: false, detail: "locked but not declared in flake.nix"}]
        }
        if $edge == null {
            return [{input: $label, ok: false, detail: "declared in flake.nix but not locked"}]
        }

        # the outermost flake wins, its overrides come first
        let input = $overrides | where path == $at | get --optional 0.input | default (absolute-follows $own $path)
        if $input.follows != null {
            if $edge != $input.follows {
                return [{input: $label, ok: false, detail: $"has to follow ($input.follows | to nuon) but is locked to ($edge | to nuon)"}]
            }
            return []
        }
        if ($edge | describe) != string {
            return [{input: $label, ok: false, detail: $"locked to follow ($edge | to nuon) but flake.nix doesn't"}]
        }

        let node = $lock.nodes | get $edge
        let ref = $input.ref | default {type: indirect, id: $name}
        if not (same-record $ref $node.original) {
            return [{input: $label, ok: false, detail: $"flake.nix has ($ref | to nuon) but the lock has ($node.original | to nuon)"}]
        }
        if ($node.flake? | default true) != $own.flake {
            return [{input: $label, ok: false, detail: "flake.nix and the lock disagree on flake = false"}]
        }

        let ok = [{input: $label, ok: true, detail: "same ref as in flake.nix"}]
        let content = if $edge in $bad { null } else { upstream-flake $node }
        if $content == null {
            return $ok
        }
        $ok ++ (check-inputs $lock $edge $at (declared-inputs $content) ($overrides ++ (collect-overrides $own.inputs $at $path)) $bad)
    } | flatten
}

def main [lockfile: path = "flake.lock", --min-age: duration = 0sec] {
    let lock = open --raw $lockfile | from json
    let results = $lock.nodes | transpose name node | where name != $lock.root | each {|input|
        let original = $input.node.original?
        let locked = $input.node.locked?
        match [$original.type?, $locked.type?] {
            [github github] => (check-github $input.name $original $locked $min_age)
            [tarball tarball] => (check-channel $input.name $original $locked $min_age)
            # follows = "..." inputs have no lock of their own
            [_, null] => null
            _ => {input: $input.name, ok: false, detail: $"($original.type?) -> ($locked.type?) inputs can't be verified"}
        }
    } | compact

    let bad = $results | where not ok | get input
    let flake = open --raw ($lockfile | path dirname | path join flake.nix) | decode utf-8
    let results = $results ++ (check-inputs $lock $lock.root [] (declared-inputs $flake) [] $bad)

    print ($results | table --index false)
    let failed = $results | where not ok
    if ($failed | is-not-empty) {
        error make {msg: $"($failed | length) of ($results | length) inputs failed verification"}
    }
}
