#!/usr/bin/env python3
"""eb-local submit, through the command line of the Zig build.

submit writes one batch script per node type the site file lists in
build.node_types and hands each to sbatch, here a double that records its
arguments.
"""
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import textwrap
import time
import unittest

import binary
import support
import howto
from test_storage import StorageFixture


SBATCH = r'''#!/bin/sh
printf '%s\n' "$*" >> "$CONTROL_ROOT/sbatch-calls"
echo "Submitted batch job 4242"
'''


def _c_isspace(ch):
    return ch in " \t\n\v\f\r"


def slurm_directive_value(line):
    """Return `(flag, value)` as `sbatch` reads one `#SBATCH` option.

    The scanner is `get_argument` in the scheduler's batch option parser.
    Quotes group characters, a backslash escapes the next character, and
    an unmatched quote is an error. The shell does not parse the line.
    """
    if not line.startswith("#SBATCH"):
        raise AssertionError(line)
    ptr = line[len("#SBATCH"):]
    i = 0
    while i < len(ptr) and _c_isspace(ptr[i]):
        i += 1
    out = []
    quoted = False
    q_char = ""
    escape = False
    while i < len(ptr) and (quoted or not _c_isspace(ptr[i])) and ptr[i] != "\n":
        ch = ptr[i]
        if escape:
            escape = False
        elif ch == "\\":
            i += 1
            if i < len(ptr) and ptr[i] == " ":
                out.append(" ")
                i += 1
            else:
                escape = True
            continue
        elif quoted and ch == q_char:
            quoted = False
            i += 1
            continue
        elif not quoted and ch in "\"'":
            quoted = True
            q_char = ch
            i += 1
            continue
        elif not quoted and ch == "#":
            break
        out.append(ch)
        i += 1
    if quoted:
        raise AssertionError(f"unmatched {q_char!r} in {line}")
    text = "".join(out)
    flag, sep, value = text.partition("=")
    if not sep:
        raise AssertionError(text)
    return flag, value


@unittest.skipUnless(binary.ZIG, "submit is a feature of the Zig build")
class Submit(StorageFixture):
    def setUp(self):
        super().setUp()
        self.site = self.root / "site.toml"
        self.write_site(
            "[build.node_types]\n"
            'cpu = "-p cpu -n 16 -t 02:00:00 --constraint=local-disk"\n'
            'gpu = "-p gpu -n 16 -t 02:00:00"\n')
        self.env["EB_LOCAL_CONFIG"] = str(self.site)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        (self.bin / "sbatch").write_text(SBATCH)
        (self.bin / "sbatch").chmod(0o755)
        self.env["PATH"] = f"{self.bin}:{support.host_tools(self.root)}"

    def write_site(self, extra):
        self.site.write_text(
            "[storage]\n"
            f'node_local_root = "{self.nodes}"\n'
            'node_local_fstype = "xfs"\n'
            f'shared_scratch = ["/scratch", "{self.nodes.parent / "shared"}"]\n' + extra)
        self.site.chmod(0o644)

    def run_tool(self, args, **extra):
        argv, env = binary.command(self.script, args, dict(self.env, **extra))
        return subprocess.run(argv, env=env, cwd=self.root, capture_output=True, text=True)

    def calls(self):
        f = self.root / "sbatch-calls"
        return f.read_text().splitlines() if f.exists() else []

    def test_one_job_per_node_type_runs_this_program_with_the_recipe(self):
        run = self.run_tool(["submit", "my recipe.eb", "--robot"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        calls = self.calls()
        self.assertEqual(len(calls), 2)
        self.assertTrue(calls[0].startswith("-p cpu -n 16 -t 02:00:00 --constraint=local-disk "), calls[0])
        self.assertTrue(calls[1].startswith("-p gpu -n 16 -t 02:00:00 "), calls[1])
        self.assertEqual(run.stdout.count("Submitted batch job 4242"), 2)
        scripts = sorted((self.prefix / ".eb-local" / "jobs").iterdir())
        self.assertEqual([s.name.split("-", 1)[1] for s in scripts],
                         ["cpu-my_recipe.eb.sh", "gpu-my_recipe.eb.sh"])
        text = scripts[0].read_text()
        self.assertIn("#SBATCH --job-name=eb-local-cpu-my_recipe.eb", text)
        self.assertIn(f"#SBATCH --chdir={os.path.realpath(self.root)}", text)
        last = text.rstrip().splitlines()[-1]
        self.assertEqual(shlex.split(last)[0], "exec")
        self.assertEqual(shlex.split(last)[-2:], ["my recipe.eb", "--robot"])
        self.assertEqual(os.stat(scripts[0]).st_mode & 0o777, 0o700)

    def test_on_chooses_node_types_and_names_the_known_ones(self):
        run = self.run_tool(["submit", "--on", "gpu", "recipe.eb"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(len(self.calls()), 1)
        self.assertTrue(self.calls()[0].startswith("-p gpu "))
        run = self.run_tool(["submit", "--on", "milan", "recipe.eb"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 2)
        self.assertIn("cpu, gpu", run.stderr)

    def test_print_shows_the_jobs_and_submits_nothing(self):
        run = self.run_tool(["submit", "--print", "recipe.eb", "--dry-run"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(self.calls(), [])
        self.assertFalse(self.prefix.exists())
        self.assertIn("# cpu: ", run.stdout)
        self.assertIn("#SBATCH --job-name=eb-local-gpu-recipe.eb", run.stdout)
        # --dry-run after the recipe is eb's, not submit's.
        self.assertIn("recipe.eb --dry-run", run.stdout)

    def page_blocks(self, language):
        """The LANGUAGE source blocks of the how-to on node types, dedented."""
        text = (howto.HOWTO / "build-for-every-node-type.org").read_text()
        return [textwrap.dedent(b) for b in re.findall(rf"^ *#\+begin_src {language}\n(.*?)^ *#\+end_src\n", text, re.M | re.S)]

    def test_the_how_to_commands_run_against_its_node_types(self):
        site = self.page_blocks("toml")[0]
        self.assertTrue(site.startswith("[build.node_types]\n"), site)
        self.write_site(site)
        commands = next(b for b in self.page_blocks("bash") if b.startswith("eb-local submit ")).splitlines()
        self.assertEqual(len(commands), 3, commands)
        for line in commands:
            argv = shlex.split(line, comments=True)
            self.assertEqual(argv[:2], ["eb-local", "submit"])
            with self.subTest(command=line):
                run = self.run_tool(argv[1:], SLURM_JOB_ID="")
                self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(len(self.calls()), 3, self.calls())
        self.assertTrue(self.calls()[2].startswith("-p gpu "), self.calls())

    def test_the_how_to_shows_the_lines_explain_prints(self):
        self.write_site(self.page_blocks("toml")[0])
        command, shown = next((c, out) for c, out in howto.shown("build-for-every-node-type")
                              if c.startswith("eb-local --explain "))
        run = self.run_tool(shlex.split(command)[1:], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 0, run.stderr)
        printed = (run.stdout.replace(str(Path(binary.ZIG).resolve()), "/usr/local/bin/eb-local")
                   .replace(f"--chdir={self.root} ", "--chdir=/home/alice "))
        for line in shown.splitlines():
            self.assertIn(line + "\n", printed)
        # The line the page runs is the first job printed, without its "#   ".
        job = next(b for b in self.page_blocks("bash") if b.startswith("sbatch "))
        self.assertIn(f"#   {job}", printed)

    def batch_lines(self, text, indent):
        return [shlex.split(l[len(indent):]) for l in text.splitlines() if l.startswith(indent + "sbatch ")]

    def test_explain_and_the_refusal_outside_a_job_print_an_sbatch_line_per_node_type(self):
        explained = self.run_tool(["--explain", "my recipe.eb", "--robot"], SLURM_JOB_ID="")
        self.assertEqual(explained.returncode, 0, explained.stderr)
        lines = self.batch_lines(explained.stdout, "#   ")
        self.assertEqual([l[:3] for l in lines], [["sbatch", "-p", "cpu"], ["sbatch", "-p", "gpu"]])
        self.assertIn("--job-name=eb-local-cpu-my_recipe.eb", lines[0])
        self.assertIn(f"--chdir={self.root}", lines[0])
        self.assertIn("--output=%x-%j.out", lines[0])
        refused = self.run_tool(["my recipe.eb", "--robot"], SLURM_JOB_ID="")
        self.assertEqual(refused.returncode, 2, refused.stdout + refused.stderr)
        self.assertEqual(self.batch_lines(refused.stderr, "  "), lines)
        # Each job runs what submit's job for that node type runs.
        run = self.run_tool(["submit", "my recipe.eb", "--robot"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        script = next((self.prefix / ".eb-local" / "jobs").glob("*-cpu-*"))
        wrap = next(w for w in lines[0] if w.startswith("--wrap="))[len("--wrap="):]
        self.assertEqual(wrap, script.read_text().rstrip().splitlines()[-1])

    def test_the_printed_job_builds_in_its_allocation(self):
        explained = self.run_tool(["--explain", "my recipe.eb", "--robot"], SLURM_JOB_ID="")
        line = self.batch_lines(explained.stdout, "#   ")[1]
        wrap = next(w for w in line if w.startswith("--wrap="))[len("--wrap="):]
        _, env = binary.command(self.script, [], dict(self.env))
        job = subprocess.run(["sh", "-c", wrap], env=env, cwd=self.root, capture_output=True, text=True)
        self.assertEqual(job.returncode, 0, job.stdout + job.stderr)
        self.assertEqual(json.loads((self.root / "eb.json").read_text())["argv"], ["my recipe.eb", "--robot"])

    def test_explain_keeps_sbatch_comments_single_line_when_paths_have_newlines(self):
        nl_dir = self.root / "dir\nwith_cmd"
        nl_dir.mkdir()
        argv, env = binary.command(self.script, ["--explain", "my\nrecipe.eb", "--robot"], dict(self.env, SLURM_JOB_ID=""))
        explained = subprocess.run(argv, env=env, cwd=nl_dir, capture_output=True, text=True)
        self.assertEqual(explained.returncode, 0, explained.stderr)
        # Every line of the explain output must remain valid shell syntax and
        # not leak an uncommented line from the embedded newline in cwd/arg.
        for line in explained.stdout.splitlines():
            self.assertFalse(line.startswith("with_cmd"), explained.stdout)
            self.assertFalse(line.startswith("recipe.eb"), explained.stdout)
        replay = subprocess.run(["bash", "-n"], input=explained.stdout, capture_output=True, text=True)
        self.assertEqual(replay.returncode, 0, replay.stderr)
        sbatch_lines = [l for l in explained.stdout.splitlines() if l.startswith("#   sbatch ")]
        self.assertEqual(len(sbatch_lines), 2, explained.stdout)

    def test_submit_says_it_is_deprecated_and_still_submits(self):
        run = self.run_tool(["submit", "recipe.eb"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("eb-local: submit is deprecated and is removed in 4.0.0; eb-local --explain RECIPE"
                      " prints an sbatch line for each node type\n", run.stderr)
        self.assertEqual(len(self.calls()), 2)

    def test_without_node_types_there_is_nothing_to_submit(self):
        self.write_site("")
        run = self.run_tool(["submit", "recipe.eb"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 2)
        self.assertIn("no build.node_types", run.stderr)
        self.assertEqual(self.calls(), [])

    def test_node_types_are_checked_and_belong_to_the_site_file(self):
        for bad in ('cpu = "-p cpu; touch injected"\n', 'cpu = "-p $(id)"\n', 'cpu = "cpu"\n'):
            with self.subTest(bad=bad):
                self.write_site("[build.node_types]\n" + bad)
                run = self.run_tool(["config"], SLURM_JOB_ID="")
                self.assertEqual(run.returncode, 2, run.stdout)
                self.assertIn("build.node_types.cpu", run.stderr)
        self.assertFalse((self.root / "injected").exists())
        self.write_site("")
        user = self.root / "xdg" / "eb-local" / "config.toml"
        user.parent.mkdir(parents=True)
        user.write_text('[build.node_types]\ncpu = "-p cpu"\n')
        run = self.run_tool(["config"], SLURM_JOB_ID="", XDG_CONFIG_HOME=str(self.root / "xdg"))
        self.assertEqual(run.returncode, 2)
        self.assertIn("build.node_types is a site setting", run.stderr)

    def test_config_shows_the_node_types(self):
        run = self.run_tool(["config"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 0, run.stderr)
        rows = {l.split()[0]: l for l in run.stdout.splitlines() if l.startswith("build.node_types")}
        self.assertIn("-p cpu -n 16 -t 02:00:00 --constraint=local-disk", rows["build.node_types.cpu"])
        self.assertIn("-p gpu -n 16 -t 02:00:00", rows["build.node_types.gpu"])
        self.write_site("")
        run = self.run_tool(["config"], SLURM_JOB_ID="")
        self.assertRegex(run.stdout, r"(?m)^build\.node_types\s+\(none\)")

    def test_config_gives_each_node_type_its_own_line(self):
        run = self.run_tool(["config"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 0, run.stderr)
        lines = self.site.read_text().splitlines()
        rows = [l for l in run.stdout.splitlines() if l.startswith("build.node_types.")]
        self.assertEqual(len(rows), 2, run.stdout)
        for row in rows:
            name = row.split()[0][len("build.node_types."):]
            line = next(i for i, text in enumerate(lines, 1) if text.startswith(f"{name} = "))
            self.assertTrue(row.endswith(f"[site {self.site}:{line}]"), row)

    def test_the_old_name_build_targets_is_read_with_a_warning(self):
        self.write_site('[build.targets]\ncpu = "-p cpu -n 16"\n')
        warning = (f"eb-local: site {self.site}:5: [build.targets] is now [build.node_types];"
                   " eb-local reads the old name until 4.0.0")
        run = self.run_tool(["config"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertRegex(run.stdout, r"(?m)^build\.node_types\.cpu\s+-p cpu -n 16\s")
        self.assertIn(warning, run.stderr)
        run = self.run_tool(["submit", "recipe.eb"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(run.stderr.count(warning), 1, run.stderr)
        self.assertTrue(self.calls()[0].startswith("-p cpu -n 16 "), self.calls())
        self.write_site('[build.node_types]\ncpu = "-p cpu"\n[build.targets]\ngpu = "-p gpu"\n')
        run = self.run_tool(["config"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 2, run.stdout)
        self.assertIn("build.targets is the old name of build.node_types, which line 5 sets; keep one", run.stderr)

    def test_submit_stops_with_signal_and_skips_remaining_targets(self):
        import signal

        sbatch = self.root / "bin" / "sbatch"
        sbatch.write_text(
            "#!/bin/sh\n"
            f'printf "%s\\n" "$*" >> "{self.root / "sbatch-calls"}"\n'
            "kill -TERM $$\n",
            encoding="utf-8",
        )
        sbatch.chmod(0o755)

        run = self.run_tool(["submit", "recipe.eb"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, -signal.SIGTERM, run.stdout + run.stderr)
        self.assertEqual(len(self.calls()), 1)

    def test_duplicate_on_node_types_submit_once(self):
        run = self.run_tool(["submit", "--on", "cpu,cpu,gpu,cpu", "recipe.eb"], SLURM_JOB_ID="")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        calls = self.calls()
        self.assertEqual(len(calls), 2, calls)
        self.assertTrue(calls[0].startswith("-p cpu "), calls[0])
        self.assertTrue(calls[1].startswith("-p gpu "), calls[1])

    def test_repeated_submit_in_one_second_keeps_each_job_script(self):
        jobs = self.prefix / ".eb-local" / "jobs"
        for _ in range(10):
            if jobs.exists():
                for path in jobs.iterdir():
                    path.unlink()
            second = int(time.time())
            first = self.run_tool(["submit", "--on", "cpu", "recipe.eb", "--first"], SLURM_JOB_ID="")
            second_run = self.run_tool(["submit", "--on", "cpu", "recipe.eb", "--second"], SLURM_JOB_ID="")
            if int(time.time()) == second:
                break
        else:
            self.fail("could not run two submit commands within one second")

        self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
        self.assertEqual(second_run.returncode, 0, second_run.stdout + second_run.stderr)
        scripts = sorted(jobs.iterdir())
        self.assertEqual(len(scripts), 2, scripts)
        commands = [path.read_text().rstrip().splitlines()[-1] for path in scripts]
        self.assertTrue(any("--first" in command for command in commands), commands)
        self.assertTrue(any("--second" in command for command in commands), commands)

    def test_forced_submit_script_collision_keeps_both(self):
        jobs = self.prefix / ".eb-local" / "jobs"
        jobs.mkdir(parents=True)
        stamp = "1700000000.42"
        planted = jobs / f"{stamp}-cpu-recipe.eb.sh"
        planted.write_text("#!/bin/bash\n# planted\n", encoding="utf-8")
        planted.chmod(0o700)
        run = self.run_tool(
            ["submit", "--on", "cpu", "recipe.eb", "--marker"],
            SLURM_JOB_ID="",
            EB_LOCAL_TEST_SUBMIT_STAMP=stamp,
        )
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        scripts = sorted(p.name for p in jobs.iterdir())
        self.assertEqual(scripts, sorted([planted.name, f"{stamp}-cpu-recipe.eb-2.sh"]), scripts)
        self.assertEqual(planted.read_text(encoding="utf-8"), "#!/bin/bash\n# planted\n")
        kept = (jobs / f"{stamp}-cpu-recipe.eb-2.sh").read_text(encoding="utf-8")
        self.assertIn("--marker", kept)
        self.assertNotIn("# planted", kept)
        planned = [line for line in run.stdout.splitlines() if line.startswith("eb-local: cpu: ")]
        self.assertEqual(len(planned), 1, run.stdout)
        self.assertTrue(planned[0].endswith(str(jobs / f"{stamp}-cpu-recipe.eb-2.sh")), planned[0])
        self.assertTrue(self.calls()[0].endswith(str(jobs / f"{stamp}-cpu-recipe.eb-2.sh")), self.calls())

    def test_raced_candidate_is_the_path_the_plan_submits(self):
        # The test build plants the preferred name after a stat would have
        # chosen it and before the exclusive create. The plan and sbatch
        # must both name the path that create took.
        jobs = self.prefix / ".eb-local" / "jobs"
        stamp = "1700000000.42"
        run = self.run_tool(
            ["submit", "--on", "cpu", "recipe.eb", "--marker"],
            SLURM_JOB_ID="",
            EB_LOCAL_TEST_SUBMIT_STAMP=stamp,
            EB_LOCAL_TEST_SUBMIT_RACE="1",
        )
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        planted = jobs / f"{stamp}-cpu-recipe.eb.sh"
        taken = jobs / f"{stamp}-cpu-recipe.eb-2.sh"
        self.assertEqual(planted.read_text(encoding="utf-8"), "#!/bin/bash\n# raced\n")
        self.assertNotIn("--marker", planted.read_text(encoding="utf-8"))
        kept = taken.read_text(encoding="utf-8")
        self.assertIn("--marker", kept)
        self.assertNotIn("# raced", kept)
        self.assertEqual(os.stat(taken).st_mode & 0o777, 0o700)
        calls = self.calls()
        self.assertEqual(len(calls), 1, calls)
        planned = [line for line in run.stdout.splitlines() if line.startswith("eb-local: cpu: ")]
        self.assertEqual(len(planned), 1, run.stdout)
        self.assertTrue(planned[0].endswith(" " + str(taken)), planned[0])
        self.assertFalse(planned[0].endswith(" " + str(planted)), planned[0])
        self.assertTrue(calls[0].endswith(" " + str(taken)), calls[0])

    def test_print_does_not_create_a_raced_submit_script(self):
        run = self.run_tool(
            ["submit", "--print", "--on", "cpu", "recipe.eb"],
            SLURM_JOB_ID="",
            EB_LOCAL_TEST_SUBMIT_STAMP="1700000000.42",
            EB_LOCAL_TEST_SUBMIT_RACE="1",
        )
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(self.calls(), [])
        self.assertFalse((self.prefix / ".eb-local").exists())

    def test_submit_script_sync_or_close_failure_is_not_success(self):
        # A lost write shows up from fsync or close. The script must not be
        # handed to sbatch, and the errno must be the one those calls return.
        jobs = self.prefix / ".eb-local" / "jobs"
        calls = self.root / "sbatch-calls"

        def reset():
            if calls.exists():
                calls.unlink()
            if jobs.exists():
                for path in jobs.iterdir():
                    path.unlink()

        control = self.run_tool(["submit", "--on", "cpu", "recipe.eb"], SLURM_JOB_ID="")
        self.assertEqual(control.returncode, 0, control.stdout + control.stderr)
        self.assertEqual(len(self.calls()), 1)
        reset()

        for hook in ("EB_LOCAL_TEST_FSYNC_ERRNO", "EB_LOCAL_TEST_CLOSE_ERRNO"):
            with self.subTest(hook=hook):
                reset()
                got = self.run_tool(
                    ["submit", "--on", "cpu", "recipe.eb"],
                    SLURM_JOB_ID="",
                    **{hook: "EIO"},
                )
                self.assertEqual(got.returncode, 2, got.stdout + got.stderr)
                self.assertIn("cannot write ", got.stderr)
                self.assertIn("[Errno 5] Input/output error", got.stderr)
                self.assertNotIn("Submitted batch job", got.stdout)
                self.assertEqual(self.calls(), [])
                self.assertEqual(list(jobs.iterdir()), [])

    def test_sbatch_directives_quote_paths_containing_spaces(self):
        spaced_cwd = self.root / "work dir"
        spaced_cwd.mkdir()
        run = subprocess.run(
            [binary.ZIG, "submit", "--on", "cpu", "--print", "recipe.eb"],
            cwd=spaced_cwd,
            env=dict(self.env, SLURM_JOB_ID=""),
            text=True,
            capture_output=True,
        )
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn(f'#SBATCH --output="{self.prefix}/.eb-local/logs/submit-cpu-%j.out"\n', run.stdout)
        self.assertIn(f'#SBATCH --chdir="{os.path.realpath(spaced_cwd)}"\n', run.stdout)

    def test_sbatch_directives_quote_paths_containing_apostrophes(self):
        # `sbatch` reads `#SBATCH` with its own scanner: an apostrophe
        # starts a quote, and a missing closer rejects the script. The
        # shell never sees the line, because it is a comment.
        work = self.root / "o'brien"
        work.mkdir()
        prefix = self.root / "o'prefix"
        run = subprocess.run(
            [binary.ZIG, "submit", "--on", "cpu", "--print", "cost$'recipe.eb", "--opt=$HOME"],
            cwd=work,
            env=dict(self.env, SLURM_JOB_ID="", EB_LOCAL_PREFIX=str(prefix)),
            text=True,
            capture_output=True,
        )
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        script = run.stdout[run.stdout.index("#!/bin/bash"):]
        expected = {
            "--chdir": os.path.realpath(work),
            "--output": f"{prefix}/.eb-local/logs/submit-cpu-%j.out",
        }
        for line in script.splitlines():
            if not line.startswith("#SBATCH --"):
                continue
            flag, value = slurm_directive_value(line)
            if flag in expected:
                self.assertEqual(value, expected.pop(flag), line)
        self.assertEqual(expected, {}, script)
        command = script.rstrip().splitlines()[-1]
        self.assertEqual(shlex.split(command)[-2:], ["cost$'recipe.eb", "--opt=$HOME"])


if __name__ == "__main__":
    unittest.main()
