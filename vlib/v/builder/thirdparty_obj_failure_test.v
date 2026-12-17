module builder

// cx-home/v#135: a third-party C compile that fails and writes nothing must
// still say how it failed — the exit status, or the signal that stopped the
// compiler — instead of an empty 'builder error:'.
import os

fn run_thirdparty_failure_case(name string, fail_body string) os.Result {
	test_root := os.join_path(os.vtmp_dir(), 'v_builder_tp_fail_${name}_${os.getpid()}')
	os.rmdir_all(test_root) or {}
	os.mkdir_all(test_root) or { panic(err) }
	fake_cc := os.join_path(test_root, 'fake-cc')
	os.write_file(os.join_path(test_root, 'v135src.c'), 'int v135_answer(void) { return 42; }\n') or {
		panic(err)
	}
	os.write_file(os.join_path(test_root, 'main.v'),
		'#flag @DIR/v135src.o\nfn C.v135_answer() int\nfn main() {\n\tprintln(C.v135_answer())\n}\n') or {
		panic(err)
	}
	// The fake compiler fails only the third-party object compile, silently;
	// everything else goes to the system C compiler.
	os.write_file(fake_cc,
		'#!/bin/sh\nfor a in "$@"; do\n\tcase "$a" in *v135src.c) ${fail_body} ;; esac\ndone\nexec cc "$@"\n') or {
		panic(err)
	}
	os.chmod(fake_cc, 0o700) or { panic(err) }
	old_vflags := os.getenv_opt('VFLAGS')
	old_vcache := os.getenv_opt('VCACHE')
	os.unsetenv('VFLAGS')
	os.setenv('VCACHE', os.join_path(test_root, 'cache'), true)
	defer {
		if vflags := old_vflags {
			os.setenv('VFLAGS', vflags, true)
		}
		if vcache := old_vcache {
			os.setenv('VCACHE', vcache, true)
		} else {
			os.unsetenv('VCACHE')
		}
		os.rmdir_all(test_root) or {}
	}
	return os.execute('${os.quoted_path(@VEXE)} -cc ${os.quoted_path(fake_cc)} -o ${os.quoted_path(os.join_path(test_root,
		'main'))} ${os.quoted_path(os.join_path(test_root, 'main.v'))}')
}

fn test_silent_thirdparty_compile_failure_prints_exit_status() {
	$if windows {
		return
	}
	res := run_thirdparty_failure_case('exit3', 'exit 3')
	assert res.exit_code != 0, res.output
	assert res.output.contains('Failed build_thirdparty_obj_file'), res.output
	assert res.output.contains('exited with status 3'), res.output
	assert !res.output.contains('builder error: \n'), res.output
}

fn test_signalled_thirdparty_compile_failure_prints_the_signal() {
	$if windows {
		return
	}
	res := run_thirdparty_failure_case('kill9', 'kill -9 $$')
	assert res.exit_code != 0, res.output
	assert res.output.contains('Failed build_thirdparty_obj_file'), res.output
	assert res.output.contains('killed by signal 9'), res.output
}
