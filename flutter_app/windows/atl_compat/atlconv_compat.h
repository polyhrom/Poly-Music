#pragma once

#include <windows.h>

#include <vector>

namespace poly_atl_compat {

class CA2W {
 public:
  explicit CA2W(LPCSTR psz, UINT code_page = CP_ACP) noexcept {
    if (psz == nullptr) {
      stack_[0] = L'\0';
      m_psz = stack_;
      return;
    }
    const int needed = ::MultiByteToWideChar(code_page, 0, psz, -1, nullptr, 0);
    if (needed <= 0) {
      stack_[0] = L'\0';
      m_psz = stack_;
      return;
    }
    if (static_cast<size_t>(needed) <= sizeof(stack_) / sizeof(stack_[0])) {
      ::MultiByteToWideChar(code_page, 0, psz, -1, stack_, needed);
      m_psz = stack_;
    } else {
      heap_.resize(static_cast<size_t>(needed));
      ::MultiByteToWideChar(code_page, 0, psz, -1, heap_.data(), needed);
      m_psz = heap_.data();
    }
  }

  CA2W(const CA2W&) = delete;
  CA2W& operator=(const CA2W&) = delete;

  operator LPCWSTR() const noexcept { return m_psz; }
  operator LPWSTR() const noexcept { return m_psz; }

  LPWSTR m_psz = nullptr;

 private:
  wchar_t stack_[128]{};
  std::vector<wchar_t> heap_;
};

class CW2A {
 public:
  explicit CW2A(LPCWSTR psz, UINT code_page = CP_ACP) noexcept {
    if (psz == nullptr) {
      stack_[0] = '\0';
      m_psz = stack_;
      return;
    }
    const int needed =
        ::WideCharToMultiByte(code_page, 0, psz, -1, nullptr, 0, nullptr, nullptr);
    if (needed <= 0) {
      stack_[0] = '\0';
      m_psz = stack_;
      return;
    }
    if (static_cast<size_t>(needed) <= sizeof(stack_)) {
      ::WideCharToMultiByte(code_page, 0, psz, -1, stack_, needed, nullptr,
                            nullptr);
      m_psz = stack_;
    } else {
      heap_.resize(static_cast<size_t>(needed));
      ::WideCharToMultiByte(code_page, 0, psz, -1, heap_.data(), needed,
                            nullptr, nullptr);
      m_psz = heap_.data();
    }
  }

  CW2A(const CW2A&) = delete;
  CW2A& operator=(const CW2A&) = delete;

  operator LPCSTR() const noexcept { return m_psz; }
  operator LPSTR() const noexcept { return m_psz; }

  LPSTR m_psz = nullptr;

 private:
  char stack_[256]{};
  std::vector<char> heap_;
};

}  // namespace poly_atl_compat

using poly_atl_compat::CA2W;
using poly_atl_compat::CW2A;
