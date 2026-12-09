// [gta-recomp] Host clock, timed waits and a recursive lock that cost the same with every Windows C++ library
// (docs/PERFORMANCE.md 29). llvm-mingw's libc++ makes steady_clock::now an out-of-line call with two 64-bit divisions
// (MSVC's STL: inline, a multiply for the usual 10 MHz QueryPerformanceCounter); its timed condition-variable waits
// truncate the timeout to whole milliseconds through system_clock, so a wait with less than 1 ms left returns at once
// and a wait_for(1 ms) loop or the last millisecond of a wait_until spins; its recursive_mutex is a CRITICAL_SECTION
// (MSVC's: an SRW lock). hostNow() / waitUntil() / waitFor() / RecursiveMutex are steady_clock::now,
// condition_variable's waits and recursive_mutex everywhere else; on Windows with libc++ they go to
// QueryPerformanceCounter, SleepConditionVariableSRW with the timeout rounded up (as MSVC's STL does) and a std::mutex
// (an SRW lock) with an owner and a depth.
#pragma once

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <mutex>
#include <thread>
#include <type_traits>


#include <cfenv>
#include <cstdint>
#include <functional>
#include <pthread.h>

namespace ps2x
{
    // [gta-recomp] The host's floating-point control word: MXCSR on x86-64, FPCR on arm64 (macOS, docs/MACOS.md).
    // The VU and the native draws run toward zero; the word is passed between threads (the render worker runs work in
    // the game thread's mode). fegetround / fesetround would also reprogram the x87 unit on x64 (PERFORMANCE.md 12),
    // and sse2neon's _mm_getcsr only emulates the rounding bits - so the register itself, on both.
    using FpControl = uint32_t;
    inline FpControl fpControl() noexcept
    {
        uint64_t v;
        __asm__ __volatile__("mrs %0, fpcr" : "=r"(v));
        return static_cast<FpControl>(v);
    }
    inline void setFpControl(FpControl c) noexcept
    {
        const uint64_t v = c;
        __asm__ __volatile__("msr fpcr, %0" : : "r"(v));
    }
    // FPCR.RMode (bits 22-23): 0 nearest, 1 toward +inf, 2 toward -inf, 3 toward zero (scalar and NEON alike)
    constexpr FpControl kFpRoundMask = 3u << 22;
    constexpr FpControl roundBits(int mode) noexcept
    {
        return (mode == FE_UPWARD ? 1u : mode == FE_DOWNWARD ? 2u : mode == FE_TOWARDZERO ? 3u : 0u) << 22;
    }
    constexpr int roundMode(FpControl c) noexcept
    {
        const unsigned rm = (c >> 22) & 3u;
        return rm == 0u ? FE_TONEAREST : rm == 1u ? FE_UPWARD : rm == 2u ? FE_DOWNWARD : FE_TOWARDZERO;
    }
    inline void cpuRelax() noexcept { __asm__ __volatile__("yield"); }
    // the rounding mode alone, as FE_* values
    inline int fpRounding() noexcept { return roundMode(fpControl()); }
    inline void setFpRounding(int mode) noexcept { setFpControl((fpControl() & ~kFpRoundMask) | roundBits(mode)); }
    // `c` with round toward zero (the VU's mode)
    constexpr FpControl towardZero(FpControl c) noexcept { return (c & ~kFpRoundMask) | roundBits(FE_TOWARDZERO); }

    // [gta-recomp] A thread with a stack of its own size: macOS gives a std::thread 512 KB (Linux 8 MB, the
    // rlimit; Windows 1 MB), too little for deep guest call chains with the generated code's large frames. Windows
    // keeps std::thread (its stack follows the exe's reserve). `interactive`: macOS QoS user-interactive, so the
    // scheduler keeps it on the performance cores. Join or detach it before it is destroyed, as a std::thread.
    constexpr size_t kGuestThreadStack = 16u << 20;
    class Thread
    {
    public:
        Thread() = default;
        Thread(size_t stackBytes, bool interactive, std::function<void()> fn);
        Thread(Thread &&o) noexcept { swap(o); }
        Thread &operator=(Thread &&o) noexcept
        {
            Thread(std::move(o)).swap(*this);
            return *this;
        }
        Thread(const Thread &) = delete;
        Thread &operator=(const Thread &) = delete;
        ~Thread();
        bool joinable() const noexcept;
        void join();
        void detach();

    private:
        void swap(Thread &o) noexcept;
        pthread_t m_thread{};
        bool m_running = false;
    };

    inline std::chrono::steady_clock::time_point hostNow() noexcept { return std::chrono::steady_clock::now(); }

    template <class Clock, class Duration>
    std::cv_status waitUntil(std::condition_variable &cv, std::unique_lock<std::mutex> &lock,
                             const std::chrono::time_point<Clock, Duration> &deadline)
    {
        return cv.wait_until(lock, deadline);
    }

    template <class Clock, class Duration, class Predicate>
    bool waitUntil(std::condition_variable &cv, std::unique_lock<std::mutex> &lock,
                   const std::chrono::time_point<Clock, Duration> &deadline, Predicate pred)
    {
        return cv.wait_until(lock, deadline, std::move(pred));
    }

    template <class Rep, class Period>
    std::cv_status waitFor(std::condition_variable &cv, std::unique_lock<std::mutex> &lock,
                           const std::chrono::duration<Rep, Period> &d)
    {
        return cv.wait_for(lock, d);
    }

    template <class Rep, class Period, class Predicate>
    bool waitFor(std::condition_variable &cv, std::unique_lock<std::mutex> &lock,
                 const std::chrono::duration<Rep, Period> &d, Predicate pred)
    {
        return cv.wait_for(lock, d, std::move(pred));
    }

    using RecursiveMutex = std::recursive_mutex;
}
