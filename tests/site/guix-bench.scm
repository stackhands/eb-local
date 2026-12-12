;; One library and N programs linked against it. With BENCH_GRAFT=1 the
;; library carries a replacement (a graft); without it, it does not.
;;   BENCH_N=10 BENCH_SALT=x guix build --no-grafts -f guix-bench.scm   ; originals
;;   BENCH_N=10 BENCH_SALT=x BENCH_GRAFT=1 guix build -f guix-bench.scm ; grafted
(use-modules (guix packages) (guix gexp) (guix build-system trivial)
             (guix licenses) (gnu packages commencement) (gnu packages bash)
             (gnu packages base) (srfi srfi-1))

(define n (string->number (or (getenv "BENCH_N") "10")))
(define salt (or (getenv "BENCH_SALT") "0"))
(define graft? (getenv "BENCH_GRAFT"))

(define (val version value)
  (package
    (name "benchval")
    (version version)
    (source #f)
    (build-system trivial-build-system)
    (native-inputs (list gcc-toolchain))
    (arguments
     (list #:modules '((guix build utils))
           #:builder
           #~(begin
               (use-modules (guix build utils))
               (setenv "PATH" (string-append #$(this-package-native-input "gcc-toolchain") "/bin"))
               (mkdir-p (string-append #$output "/lib"))
               (call-with-output-file "v.c"
                 (lambda (p) (format p "/* ~a */ int val(void) { return ~a; }~%" #$salt #$value)))
               (invoke "gcc" "-shared" "-fPIC" "-Wl,-soname,libval.so.1"
                       "-o" (string-append #$output "/lib/libval.so.1") "v.c")
               (symlink "libval.so.1" (string-append #$output "/lib/libval.so")))))
    (home-page "https://example.org")
    (synopsis "A library with one function")
    (description "A library with one function, in two versions with one interface.")
    (license public-domain)))

;; Grafts need store paths of equal length: both versions are three characters.
(define val-new (val "1.1" 2))
(define val-old
  (let ((p (val "1.0" 1)))
    (if graft? (package (inherit p) (replacement val-new)) p)))

(define (tool i)
  (package
    (name (string-append "benchtool" (number->string i)))
    (version "1.0")
    (source #f)
    (build-system trivial-build-system)
    (native-inputs (list gcc-toolchain))
    (inputs (list val-old))
    (arguments
     (list #:modules '((guix build utils))
           #:builder
           #~(begin
               (use-modules (guix build utils))
               (setenv "PATH" (string-append #$(this-package-native-input "gcc-toolchain") "/bin"))
               (let ((lib (string-append #$(this-package-input "benchval") "/lib")))
                 (mkdir-p (string-append #$output "/bin"))
                 (mkdir-p (string-append #$output "/lib/pkgconfig"))
                 (call-with-output-file "t.c"
                   (lambda (p)
                     (display "#include <stdio.h>\nint val(void);\nint main(void) { printf(\"val %d\\n\", val()); return 0; }\n" p)))
                 (invoke "gcc" "-o" (string-append #$output "/bin/tool") "t.c"
                         (string-append "-L" lib) "-lval"
                         (string-append "-Wl,-rpath," lib))
                 (call-with-output-file (string-append #$output "/lib/pkgconfig/tool.pc")
                   (lambda (p)
                     (format p "Name: tool~%Version: 1.0~%Description: tool ~a~%Libs: -L~a -lval~%" #$salt lib)))))))
    (home-page "https://example.org")
    (synopsis "A program that calls the library")
    (description "A program that calls the library.")
    (license public-domain)))

(map tool (iota n))
