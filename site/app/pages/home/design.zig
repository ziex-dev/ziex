//! Home page design A/B switch: true serves the framed redesign, false the classic page.
pub const redesign = true;

pub const css_href = if (redesign) "/assets/home.css" else "/assets/home-classic.css";
