// Swift Package Manager forwarder. Do not add code here.
//
// 与 libfastdev_quickjs_runtime.cpp 同理：SwiftPM 不能引用包外源码，
// 这里按相对路径 include 共享的 native/cxx/pomelo_engine_host.cpp。
#ifndef CONFIG_VERSION
#define CONFIG_VERSION "ng-0.14.0"
#endif
#pragma clang diagnostic ignored "-Wunused-function"
#pragma clang diagnostic ignored "-Wunused-variable"
#pragma clang diagnostic ignored "-Wunused-parameter"
#pragma clang diagnostic ignored "-Wunused-but-set-variable"

#include "../../../../../native/cxx/pomelo_engine_host.cpp"
